# typed: true
# frozen_string_literal: true

require "concurrent/atomic/atomic_boolean"
require "concurrent/atomic/atomic_fixnum"
require "concurrent/atomic/event"
require "monitor"
require "good_job/reactor"

module GoodJob # :nodoc:
  #
  # A database connection held outside the connection pool, managed on a {GoodJob::Reactor}'s thread.
  # The connection is kept alive, and is replaced after connection errors and, optionally, on a schedule.
  #
  # Components (e.g. {GoodJob::Notifier} and {GoodJob::ProcessHeartbeat}) attach to the connection with
  # {#on_connect}, {#on_disconnect}, {#every}, and {#after_task}. Each must attach before {#start}. Hooks run on the
  # reactor thread in the order they were attached.
  #
  class DedicatedConnection
    # Seconds between checks of the connection
    TICK_INTERVAL = 1
    # Seconds to wait if database cannot be connected to
    RECONNECT_INTERVAL = 5
    # Number of consecutive connection errors before reporting an error
    CONNECTION_ERRORS_REPORTING_THRESHOLD = 6
    # Interval for emitting a noop SQL query to keep the connection alive
    KEEPALIVE_INTERVAL = 10
    # Seconds after which to replace the connection, when replacing it on a schedule. Long-lived connections
    # are more likely to be dropped by the network. Each connection's age is jittered by up to 10%.
    RETIREMENT_AGE = 600

    # Seconds that a shutdown waits for blocked disconnect hooks, after its own timeout ends
    FORCED_FINISH_TIMEOUT = 10

    # Connection errors that will wait {RECONNECT_INTERVAL} before reconnecting
    CONNECTION_ERRORS = %w[
      ActiveRecord::ConnectionNotEstablished
      ActiveRecord::StatementInvalid
      PG::UnableToSend
      PG::Error
    ].freeze

    include InstanceRegistry

    #: GoodJob::Reactor
    attr_reader :reactor

    # @param reactor The reactor that manages the connection. {#start} and {#shutdown} start and stop it.
    # @param name Postgres application_name of the connection.
    # @param retirement_age Seconds after which the connection is replaced; nil never replaces it.
    #: (?reactor: GoodJob::Reactor, ?name: String, ?retirement_age: (Numeric | ActiveSupport::Duration)?) -> void
    def initialize(reactor: GoodJob::Reactor.new(name: "good_job-reactor", forced_finish_timeout: FORCED_FINISH_TIMEOUT), name: "GoodJob", retirement_age: nil)
      @reactor = reactor
      @name = name
      @monitor = Monitor.new
      @started = false
      @connected = Concurrent::Event.new
      @connection_errors_count = Concurrent::AtomicFixnum.new(0)
      @connection_errors_reported = Concurrent::AtomicBoolean.new(false)
      @last_keepalive_time = Time.current

      @reactor.loop.on_error { |error| report_error(error) }
      @reactor.on_failure { |error, _resource| connection_failure(error) }

      retirement_age &&= retirement_age * (0.9 + (0.2 * Kernel.rand))
      @connection_resource = @reactor.create_resource(name: :connection, retirement_age: retirement_age, on_fault: method(:connection_fault))
      @connection_resource.around_start { |start, generation| open_connection(start, generation) }
      @connection_resource.around_finish { |finish, generation| close_connection(finish, generation) }
      @connection_resource.around_task { |task, generation| connection_task(task, generation) }
      every(TICK_INTERVAL) { reset_connection_errors }
      every(KEEPALIVE_INTERVAL, jitter: 0.1) { |generation| keepalive(generation) }
    end

    # Calls the block with each new connection's generation, before it becomes current. An error faults the connection.
    # @yield The connection's generation, whose +value+ is the connection, and whether it replaces a connection
    #   that is still connected.
    #: () { (GoodJob::Reactor::Resource::Generation generation, bool replacing) -> void } -> void
    def on_connect(&block)
      @connection_resource.around_promotion do |promotion, previous_generation, next_generation|
        if next_generation
          begin
            Rails.application.executor.wrap { yield next_generation, previous_generation&.active? || false }
          rescue StandardError => e
            # A faulted connection is replaced; a failed promotion would stop its `Resource`, which does not reconnect.
            next_generation.fault(e)
          end
        end
        promotion.call
      end
    end

    # Calls the block with each connection's generation before it is disconnected.
    # @yield The connection's generation, and whether another connection has already replaced it.
    #: () { (GoodJob::Reactor::Resource::Generation generation, bool replaced) -> void } -> void
    def on_disconnect(&block)
      @connection_resource.around_finish do |finish, generation|
        Rails.application.executor.wrap { yield generation, replaced?(generation) } if generation.value
      ensure
        finish.call
      end
    end

    # Calls the block with the current connection's generation every +seconds+.
    # @param seconds Seconds between calls.
    # @param jitter Fraction by which each interval varies.
    # @yield The connection's generation.
    #: ((Numeric | ActiveSupport::Duration) seconds, ?jitter: Numeric) { (GoodJob::Reactor::Resource::Generation generation) -> void } -> void
    def every(seconds, jitter: 0, &block)
      @connection_resource.every(seconds, jitter: jitter) { |resource| yield resource.current_generation }
    end

    # Calls the block after each task that runs on the connection (from {#every}, {#post}, or a
    # generation's watchers and timers), unless the task faulted the connection.
    # @yield The connection's generation.
    #: () { (GoodJob::Reactor::Resource::Generation generation) -> void } -> void
    def after_task(&block)
      @connection_resource.around_task do |task, generation|
        task.call
        yield generation if generation.active?
      end
    end

    # Starts the reactor, which connects in the background.
    #: -> void
    def start
      synchronize do
        return if @started && @reactor.started?

        register_instance
        @started = true
        @reactor.start(wait: false)
      end
    end

    # Whether the reactor is running.
    #: -> bool
    def running?
      @reactor.started?
    end

    # Whether the reactor has stopped and its thread has ended.
    #: -> bool
    def shutdown?
      @reactor.stopped? && @reactor.loop.finished?
    end

    # Shut down the reactor and disconnect.
    # @param timeout Seconds to wait; shares same values as {GoodJob::Reactor#stop}.
    # @return Whether the reactor has stopped and its thread has ended.
    #: (?timeout: Numeric?) -> bool
    def shutdown(timeout: -1)
      synchronize do
        if @started
          @started = false
          @reactor.stop(timeout: timeout)
        else
          @reactor.wait_for_stop(timeout: timeout)
        end
        @connected.reset if shutdown?
        shutdown?
      end
    end

    # Tests whether a connection has been established.
    # @param timeout Seconds to wait for the condition to be true, or -1 to wait forever.
    #: (?timeout: Numeric?) -> bool
    def connected?(timeout: nil)
      if timeout.nil?
        @connected.set?
      else
        @connected.wait(timeout.negative? ? nil : timeout)
      end
    end

    # Runs the block on the reactor thread with the current connection.
    # @yield The connection.
    #: () { (ActiveRecord::ConnectionAdapters::AbstractAdapter connection) -> untyped } -> GoodJob::Reactor::Result
    def post(&block)
      @connection_resource.post { |resource| yield resource.value }
    end

    private

    delegate :synchronize, to: :@monitor

    # Opens the connection of a new generation.
    # @param start Starts the generation.
    # @param generation The connection's generation.
    #: (Proc start, GoodJob::Reactor::Resource::Generation generation) -> void
    def open_connection(start, generation)
      Rails.application.executor.wrap do
        generation.value = ::GoodJob::Job.connection_pool.checkout.tap do |conn|
          ::GoodJob::Job.connection_pool.remove(conn)
        end
      end
      generation.value.execute("SET application_name = #{generation.value.quote(@name)}")
      @connected.set
      start.call
    end

    # Closes the connection of a generation. Attached first, so it is outermost: disconnects after every other hook.
    # @param finish Runs the other hooks.
    # @param generation The connection's generation.
    #: (Proc finish, GoodJob::Reactor::Resource::Generation generation) -> void
    def close_connection(finish, generation)
      finish.call
    ensure
      generation.value&.disconnect!
    end

    # Connection errors fault the connection, which is replaced after {RECONNECT_INTERVAL}.
    # @param task Runs the task.
    # @param generation The connection's generation.
    #: (Proc task, GoodJob::Reactor::Resource::Generation generation) -> void
    def connection_task(task, generation)
      Rails.application.executor.wrap { task.call }
    rescue *connection_error_classes => e
      generation.fault(e)
    end

    # Emits a noop query.
    # @param generation The connection's generation.
    #: (GoodJob::Reactor::Resource::Generation generation) -> void
    def keepalive(generation)
      raw_connection = generation.value.raw_connection
      if raw_connection.respond_to?(:async_exec)
        raw_connection.async_exec("SELECT 1")
      else
        raw_connection.execute_query("SELECT 1")
      end
      @last_keepalive_time = Time.current
    end

    # Called by the reactor after each fault.
    # @param generation The faulted generation.
    # @param _faults Number of faults in a row.
    # @return Seconds to wait before reconnecting
    #: (GoodJob::Reactor::Resource::Generation generation, Integer _faults) -> Numeric
    def connection_fault(generation, _faults)
      error = generation.fault_error #: as !nil
      ActiveSupport::Notifications.instrument("notifier_notify_error.good_job", { error: error })

      if connection_error_classes.any? { |error_class| error.is_a?(error_class) }
        @connection_errors_count.increment
        if @connection_errors_reported.false? && @connection_errors_count.value >= CONNECTION_ERRORS_REPORTING_THRESHOLD
          @connected.reset
          GoodJob._on_thread_error(error)
          @connection_errors_reported.make_true
        end
      else
        GoodJob._on_thread_error(error)
      end

      RECONNECT_INTERVAL
    end

    # Whether another connection is current, so this one is being replaced.
    # @param generation The connection's generation.
    #: (GoodJob::Reactor::Resource::Generation generation) -> bool
    def replaced?(generation)
      current = @connection_resource.current_generation
      !current.nil? && !current.equal?(generation) && current.active?
    end

    # The {CONNECTION_ERRORS} classes that are defined.
    #: -> Array[Class]
    def connection_error_classes
      @_connection_error_classes ||= CONNECTION_ERRORS.filter_map(&:safe_constantize)
    end

    # Called on the reactor thread after the `Resource` fails, which leaves it without a connection. Stops the
    # reactor, so that {#running?} is false and {#start} can start it again.
    # @param error The error of the failure.
    #: (Exception error) -> void
    def connection_failure(error)
      @reactor.stop(timeout: 0)
      report_error(error)
    end

    # Reports an error that no task or fault handled.
    # @param error The error to report.
    #: (Exception error) -> void
    def report_error(error)
      ActiveSupport::Notifications.instrument("notifier_notify_error.good_job", { error: error })
      GoodJob._on_thread_error(error)
    end

    # Clears the count of consecutive connection errors.
    #: -> void
    def reset_connection_errors
      @connection_errors_count.value = 0
      @connection_errors_reported.make_false
    end
  end
end
