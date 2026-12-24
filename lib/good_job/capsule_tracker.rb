# typed: true
# frozen_string_literal: true

require "concurrent/atomic/atomic_boolean"
require "concurrent/errors"
require "concurrent/scheduled_task"
require "securerandom"

module GoodJob # :nodoc:
  # CapsuleTracker save a record in the database and periodically refreshes it. The intention is to
  # create a heartbeat that can be used to determine whether a capsule/process is still active
  # and use that to lock (or unlock) jobs.
  class CapsuleTracker
    # The database record used for tracking.
    # @return [GoodJob::Process, nil]
    attr_reader :record

    # Number of tracked job executions.
    attr_reader :locks

    # Number of tracked job executions with advisory locks.
    # @return [Integer]
    attr_reader :advisory_locks

    include InstanceRegistry

    # @param executor The executor to use for refreshing the process record.
    #: (?executor: Concurrent::ExecutorService?) -> void
    def initialize(executor: Concurrent.global_io_executor)
      @executor = executor
      @mutex = Mutex.new
      @locks = 0
      @advisory_locked = false
      @advisory_locked_connection = nil
      @record_id = SecureRandom.uuid
      @record = nil
      @refresh_task = nil
      @pid = ::Process.pid

      register_instance
    end

    # The UUID to use for locking. May be nil if the process is not registered or is unusable/expired.
    # If UUID has not yet been persisted to the database, this method will make a query to insert or update it.
    #: -> String?
    def id_for_lock
      synchronize(with_connection: true) do
        next if @locks.zero?

        if @record
          @record.refresh_if_stale
        else
          @record = GoodJob::Process.find_or_create_record(id: @record_id)
          create_refresh_task
        end
        @record&.id
      end
    end

    # Whether the tracker has no active registrations and can be removed from {.instances}.
    # It is re-added to {.instances} when it is registered again.
    #: -> bool
    def prunable?
      @locks.zero?
    end

    # The expected UUID of the process for use in inspection.
    # Use {#id_for_lock} if using this as a lock key.
    #: -> String
    def process_id
      reset if forked?
      @record_id
    end

    # Registers the current process around a job execution site.
    # +register+ is expected to be called multiple times in a process, but should be advisory locked only once (in a single thread).
    # @param with_advisory_lock Whether the lock strategy should use an advisory lock.
    #   The connection must be retained to hold the advisory lock.
    # @param advisory_lock_connection Persistent connection that holds the advisory lock, such as a dedicated LISTEN connection.
    # @yield If a block is given, the process will be unregistered after the block completes.
    # @return The block's return value, or +nil+ if no block is given.
    #: [R] (?with_advisory_lock: bool, ?advisory_lock_connection: ActiveRecord::ConnectionAdapters::AbstractAdapter?) ?{ () -> R } -> R?
    def register(with_advisory_lock: false, advisory_lock_connection: nil, &block)
      # Retain implicit session locks until unregister, including on Rails < 7.2
      # where with_connection always returns a newly borrowed connection.
      GoodJob::Process.lease_connection if with_advisory_lock && advisory_lock_connection.nil?

      register_instance
      synchronize(with_connection: with_advisory_lock) do
        if with_advisory_lock && !advisory_locked?
          if @record
            @record.advisory_lock!(connection: advisory_lock_connection)
            @record.update(lock_type: :advisory)
          else
            @record = GoodJob::Process.find_or_create_record(id: @record_id, with_advisory_lock: true, advisory_lock_connection: advisory_lock_connection)
            create_refresh_task
          end
          @advisory_locked = true
          @advisory_locked_connection = advisory_lock_connection
        end

        @locks += 1
      end
      return unless block_given?

      begin
        yield
      ensure
        unregister(with_advisory_lock: with_advisory_lock, advisory_lock_connection: advisory_lock_connection)
      end
    end

    # Unregisters the current process from the database.
    # @param with_advisory_lock Whether the lock strategy should unlock an advisory lock.
    # @param advisory_lock_connection Persistent connection holding the advisory lock.
    #: (?with_advisory_lock: bool, ?advisory_lock_connection: ActiveRecord::ConnectionAdapters::AbstractAdapter?) -> void
    def unregister(with_advisory_lock: false, advisory_lock_connection: nil)
      synchronize(with_connection: true) do
        return if @locks.zero?

        # Only advisory callers may check liveness: the LISTEN connection belongs
        # to the notifier thread and must not be pinged by job-execution threads.
        if with_advisory_lock && @advisory_locked
          active = advisory_locked?
          if !active || matches_advisory_locked_connection?(advisory_lock_connection)
            # Move remaining jobs to heartbeat liveness before releasing the lock; otherwise
            # another process's cleanup can see an unlocked advisory record and release them.
            @record&.update(lock_type: nil) if @locks > 1
            @record.advisory_unlock(connection: advisory_lock_connection) if active
            @advisory_locked = false
            @advisory_locked_connection = nil
          end
        end

        if @locks == 1
          @record&.destroy
          @record = nil
          @advisory_locked = false
          @advisory_locked_connection = nil
          cancel_refresh_task
        end

        @locks -= 1
      end
    end

    # Cleans up inactive process records from the database.
    # @return [void]
    delegate :cleanup, to: :'GoodJob::Process'

    # Refreshes the process record in the database.
    # @param silent Whether to silence logging.
    # @param connection Connection outside the pool to refresh with.
    #   When given, the record is only refreshed when stale, inactive records are not cleaned up, and no pooled connection is used.
    # @return Whether the record was refreshed.
    #: (?silent: bool, ?connection: ActiveRecord::ConnectionAdapters::AbstractAdapter?) -> bool?
    def renew(silent: false, connection: nil)
      if connection
        return synchronize do
          next false unless @record&.stale?

          GoodJob::Process.with_logger_silenced(silent: silent) { @record.refresh_with(connection) }
          true
        end
      end

      synchronize(with_connection: true) do
        GoodJob::Process.with_logger_silenced(silent: silent) do
          @record&.refresh_if_stale(cleanup: true)
        end
      end
    end

    # Tests whether an active advisory lock has been taken on the record.
    # Returns false if a specific connection was stored and it is no longer alive.
    #: -> bool
    def advisory_locked?
      return false unless @advisory_locked
      return true if @advisory_locked_connection.nil?
      return false unless @record

      @record.advisory_lock_active_on?(@advisory_locked_connection)
    end

    # Report errors from the refresh task.
    # @!visibility private
    # @param _time Time the task finished.
    # @param _output Value returned by the task.
    # @param thread_error Error raised by the task, if any.
    #: (Time _time, untyped _output, Exception? thread_error) -> void
    def task_observer(_time, _output, thread_error)
      GoodJob._on_thread_error(thread_error) if thread_error && !thread_error.is_a?(Concurrent::CancelledOperationError)
    end

    private

    # How long to wait before refreshing the process record.
    #: -> ActiveSupport::Duration
    def task_interval
      GoodJob::Process::STALE_INTERVAL + jitter
    end

    # Random extra delay that spreads out refreshes across processes.
    #: -> ActiveSupport::Duration
    def jitter
      GoodJob::Process::STALE_INTERVAL * 0.1 * Kernel.rand
    end

    # Schedule a task to refresh the process record.
    # @param delay Seconds to wait before refreshing. Defaults to {#task_interval}.
    #: (?delay: Numeric?) -> void
    def create_refresh_task(delay: nil)
      return if @refresh_task
      return unless @executor

      delay ||= task_interval
      refresh_task = Concurrent::ScheduledTask.new(delay.to_f, executor: @executor) do
        Rails.application.executor.wrap do
          acquired = Concurrent::AtomicBoolean.new(false)
          begin
            # Match notifier/job lock ordering: acquire a connection before the mutex.
            GoodJob::Process.connection_pool.with_connection do
              acquired.make_true
              synchronize { renew(silent: true) if @locks.positive? }
            end
          rescue ActiveRecord::ConnectionTimeoutError
            raise if acquired.true?
          ensure
            synchronize do
              if @refresh_task.equal?(refresh_task)
                @refresh_task = nil
                create_refresh_task if @locks.positive?
              end
            end
          end
        end
      end
      @refresh_task = refresh_task
      @refresh_task.add_observer(self, :task_observer)
      @refresh_task.execute
    end

    # Cancel the scheduled refresh task.
    #: -> void
    def cancel_refresh_task
      @refresh_task&.cancel
      @refresh_task = nil
    end

    # Reset the tracker state while holding the mutex.
    #: -> void
    def reset
      synchronize { ns_reset }
    end

    # Reset lazily after a fork (rather than with an ActiveSupport::ForkTracker callback)
    # so that the tracker is not retained after it is no longer used.
    #: -> bool
    def forked?
      @pid != ::Process.pid
    end

    # Reset the tracker state. The caller must hold the mutex.
    #: -> void
    def ns_reset
      @pid = ::Process.pid
      @record_id = SecureRandom.uuid
      @record = nil
      @advisory_locked = false
      @advisory_locked_connection = nil
    end

    # Whether the given connection holds the tracked advisory lock.
    # @param conn The connection to check.
    #: (ActiveRecord::ConnectionAdapters::AbstractAdapter? conn) -> bool
    def matches_advisory_locked_connection?(conn)
      return true if @advisory_locked_connection.nil?
      return false unless conn && @record

      @record.advisory_lock_active_on?(conn)
    end

    # Synchronize must always be called from within a Rails Executor; it may deadlock if the order is reversed.
    # Database operations must also acquire a pooled connection before the mutex.
    # @param with_connection Whether to check out a database connection before taking the mutex.
    # @yield Code to run while holding the mutex.
    # @return The block's return value.
    #: [R] (?with_connection: bool) { () -> R } -> R
    def synchronize(with_connection: false, &block)
      if with_connection
        GoodJob::Process.connection_pool.with_connection { synchronize(&block) }
      elsif @mutex.owned?
        yield
      else
        @mutex.synchronize do
          ns_reset if forked?
          yield
        end
      end
    end
  end
end
