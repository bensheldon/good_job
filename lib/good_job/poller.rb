# typed: true
# frozen_string_literal: true

require "concurrent/array"
require 'concurrent/atomic/atomic_boolean'
require "concurrent/timer_task"

module GoodJob # :nodoc:
  #
  # Pollers regularly wake up execution threads to check for new work.
  #
  class Poller
    # Defaults for instance of Concurrent::TimerTask.
    # The timer controls how and when sleeping threads check for new work.
    DEFAULT_TIMER_OPTIONS = {
      execution_interval: Configuration::DEFAULT_POLL_INTERVAL,
      run_now: true,
    }.freeze

    include InstanceRegistry

    # Creates GoodJob::Poller from a GoodJob::Configuration instance.
    # @param configuration The configuration to read the poll interval from.
    #: (GoodJob::Configuration configuration) -> GoodJob::Poller
    def self.from_configuration(configuration)
      GoodJob::Poller.new(poll_interval: configuration.poll_interval)
    end

    # List of recipients that will receive notifications.
    #: Concurrent::Array
    attr_reader :recipients

    # @param recipients Objects that respond to +#call+, or +[object, method_name]+ pairs.
    # @param poll_interval number of seconds between polls
    #: (*untyped recipients, ?poll_interval: Numeric?) -> void
    def initialize(*recipients, poll_interval: nil)
      @recipients = Concurrent::Array.new(recipients)

      @timer_options = DEFAULT_TIMER_OPTIONS.dup
      @timer_options[:execution_interval] = poll_interval if poll_interval.present?

      create_timer
    end

    # Tests whether the timer is running.
    # @return [true, false, nil]
    delegate :running?, to: :timer, allow_nil: true

    # Tests whether the timer is shutdown.
    #: -> bool
    def shutdown?
      timer ? timer.shutdown? : true
    end

    # Shut down the poller.
    # Use {#shutdown?} to determine whether threads have stopped.
    # @param timeout Seconds to wait for active threads.
    #   * +nil+, the scheduler will trigger a shutdown but not wait for it to complete.
    #   * +-1+, the scheduler will wait until the shutdown is complete.
    #   * +0+, the scheduler will immediately shutdown and stop any threads.
    #   * A positive number will wait that many seconds before stopping any remaining active threads.
    #: (?timeout: Numeric?) -> void
    def shutdown(timeout: -1)
      current_timer = timer
      return if current_timer.nil? || current_timer.shutdown?

      current_timer.shutdown if current_timer.running?

      if current_timer.shuttingdown? && timeout # rubocop:disable Style/GuardClause
        timer_wait = timeout.negative? ? nil : timeout
        current_timer.kill unless current_timer.wait_for_termination(timer_wait)
      end
    end

    # Restart the poller.
    # When shutdown, start; or shutdown and start.
    # @param timeout Seconds to wait; shares same values as {#shutdown}.
    #: (?timeout: Numeric?) -> void
    def restart(timeout: -1)
      shutdown(timeout: timeout) if running?
      create_timer
    end

    # Invoked on completion of TimerTask task.
    # @!visibility private
    # @param time The time the task finished.
    # @param executed_task The result of the task.
    # @param thread_error The error raised by the task, if any.
    #: (Time time, untyped executed_task, Exception? thread_error) -> void
    def timer_observer(time, executed_task, thread_error)
      GoodJob._on_thread_error(thread_error) if thread_error
      ActiveSupport::Notifications.instrument("finished_timer_task", { result: executed_task, error: thread_error, time: time })
    end

    private

    #: Concurrent::TimerTask?
    attr_reader :timer

    #: -> void
    def create_timer
      register_instance
      return if @timer_options[:execution_interval] <= 0

      @timer = Concurrent::TimerTask.new(@timer_options) do
        recipients.each do |recipient|
          target, method_name = recipient.is_a?(Array) ? recipient : [recipient, :call]
          target.send(method_name)
        end
      end
      @timer.add_observer(self, :timer_observer)
      @timer.execute
    end
  end
end
