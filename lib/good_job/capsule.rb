# typed: true
# frozen_string_literal: true

module GoodJob
  # A GoodJob::Capsule contains the resources necessary to execute jobs, including
  # a {GoodJob::Scheduler}, {GoodJob::Poller}, {GoodJob::DedicatedConnection} (with a {GoodJob::Notifier} and {GoodJob::ProcessHeartbeat}), and {GoodJob::CronManager}.
  # GoodJob creates a default capsule on initialization.
  class Capsule
    include InstanceRegistry

    delegate :register, :renew, :unregister, :id_for_lock, to: :@tracker, prefix: :_tracker

    # Tracks this capsule's process record.
    #: GoodJob::CapsuleTracker
    attr_reader :tracker

    # @param configuration Configuration to use for this capsule.
    #: (?configuration: GoodJob::Configuration?) -> void
    def initialize(configuration: nil)
      @configuration = configuration
      @startable = true
      @started_at = nil
      @mutex = Mutex.new

      @shared_executor = GoodJob::SharedExecutor.new #: GoodJob::SharedExecutor
      @tracker = GoodJob::CapsuleTracker.new(executor: @shared_executor)
      @lower_thread_priority = nil

      register_instance
    end

    # Start the capsule once. After a shutdown, {#restart} must be used to start again.
    # @param force Start the capsule even if it was shut down.
    # @return The time the capsule started, or +nil+ if it didn't start.
    #: (?force: bool) -> (Time | ActiveSupport::TimeWithZone)?
    def start(force: false)
      return unless startable?(force: force)

      @mutex.synchronize do
        return unless startable?(force: force)

        register_instance

        @reactor = GoodJob::Reactor.new(name: "good_job-reactor", forced_finish_timeout: GoodJob::DedicatedConnection::FORCED_FINISH_TIMEOUT)
        # The advisory lock heartbeat holds its lock on the connection, so the connection isn't replaced on a schedule.
        advisory_lock_heartbeat = configuration.advisory_lock_heartbeat
        retirement_age = GoodJob::DedicatedConnection::RETIREMENT_AGE unless advisory_lock_heartbeat
        @dedicated_connection = GoodJob::DedicatedConnection.new(reactor: @reactor, retirement_age: retirement_age)
        # Attach the heartbeat first, so the process is registered before LISTEN.
        @process_heartbeat = GoodJob::ProcessHeartbeat.new(dedicated_connection: @dedicated_connection, capsule: self, advisory_lock: advisory_lock_heartbeat)
        @notifier = GoodJob::Notifier.new(enable_listening: configuration.enable_listen_notify, capsule: self, dedicated_connection: @dedicated_connection)
        @poller = GoodJob::Poller.new(poll_interval: configuration.poll_interval)
        @multi_scheduler = GoodJob::MultiScheduler.from_configuration(configuration, capsule: self, warm_cache_on_initialize: true).tap do |multischeduler|
          multischeduler.lower_thread_priority = @lower_thread_priority unless @lower_thread_priority.nil?
        end
        @notifier.recipients.push([@multi_scheduler, :create_thread])
        @poller.recipients.push(-> { @multi_scheduler.create_thread({ fanout: true }) })
        @dedicated_connection.start

        @cron_manager = GoodJob::CronManager.new(configuration.cron_entries, start_on_initialize: true, graceful_restart_period: configuration.cron_graceful_restart_period, executor: @shared_executor) if configuration.enable_cron?
        @startable = false
        @started_at = Time.current
      end
    end

    # Shut down the thread pool executors.
    # @param timeout Seconds to wait for active threads.
    #   * +-1+ will wait for all active threads to complete.
    #   * +0+ will interrupt active threads.
    #   * +N+ will wait at most N seconds and then interrupt active threads.
    #   * +nil+ will trigger a shutdown but not wait for it to complete.
    #   * +NONE+ will use the configured shutdown timeout.
    #: (?timeout: Numeric | Module | nil) -> void
    def shutdown(timeout: NONE)
      timeout = configuration.shutdown_timeout if timeout == NONE
      # The connection is last: deregistering the process can wait for job threads to return pooled connections.
      GoodJob._shutdown_all([@poller, @multi_scheduler, @cron_manager, @dedicated_connection].compact, after: [@shared_executor], timeout: timeout)
      @startable = false
      @started_at = nil
    end

    # Shutdown and then start the capsule again.
    # @param timeout Seconds to wait for active threads.
    # @return The time the capsule started, or +nil+ if it didn't start.
    #: (?timeout: Numeric | Module) -> (Time | ActiveSupport::TimeWithZone)?
    def restart(timeout: NONE)
      raise ArgumentError, "Capsule#restart cannot be called with a timeout of nil" if timeout.nil?

      replaced_instances = [@notifier, @poller, @cron_manager, *@multi_scheduler&.schedulers].compact
      shutdown(timeout: timeout)
      # Start creates new components, so unregister the replaced ones to let them be garbage collected
      replaced_instances.each { |instance| instance.class.prune(instance) }
      start(force: true)
    end

    # @return Whether the capsule is currently running.
    #: () -> bool
    def running?
      @started_at.present?
    end

    # @return Whether the capsule has been shut down.
    #: () -> bool
    def shutdown?
      [@dedicated_connection, @poller, @multi_scheduler, @cron_manager].compact.all?(&:shutdown?)
    end

    # Whether the capsule has no active execution threads.
    # @param duration Seconds that the capsule must be idle.
    # @return Whether the capsule is idle
    #: (?(Numeric | ActiveSupport::Duration)? duration) -> bool
    def idle?(duration = nil)
      scheduler_stats = @multi_scheduler&.stats || {}
      is_idle = scheduler_stats.fetch(:active_execution_thread_count, 0).zero?

      if is_idle && duration
        active_at = scheduler_stats.fetch(:execution_at, nil) || @started_at
        active_at.nil? || (Time.current - active_at >= duration)
      else
        is_idle
      end
    end

    # Creates an execution thread(s) with the given attributes.
    # @param job_state See {GoodJob::Scheduler#create_thread}.
    # @return Whether the thread was created.
    #: (?Hash[Symbol, untyped]? job_state) -> bool?
    def create_thread(job_state = nil)
      start if startable?
      @multi_scheduler&.create_thread(job_state)
    end

    # UUID for this capsule; to be used for inspection (not directly for locking jobs).
    # @return [String]
    delegate :process_id, to: :@tracker

    # Set whether new execution threads run at a lower priority.
    # @param value Whether to lower thread priority.
    #: (bool? value) -> bool?
    def lower_thread_priority=(value)
      @lower_thread_priority = value
      @multi_scheduler&.lower_thread_priority = value
    end

    # Configuration for this capsule, falling back to the global configuration.
    #: () -> GoodJob::Configuration
    def configuration
      @configuration || GoodJob.configuration
    end

    private

    # Whether the capsule can be started.
    # @param force Allow starting after a shutdown.
    #: (?force: bool) -> bool
    def startable?(force: false)
      !@started_at && (@startable || force)
    end
  end
end
