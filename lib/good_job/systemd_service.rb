# typed: true
# frozen_string_literal: true

require "concurrent/errors"
require 'concurrent/timer_task'
require 'good_job/sd_notify'

module GoodJob # :nodoc:
  #
  # Manages communication with systemd to notify it about the status of the
  # GoodJob CLI. If it doesn't look like systemd is controlling the process,
  # SystemdService doesn't do anything.
  #
  class SystemdService
    # Reports errors from the watchdog task.
    # @param _time The time the task ran.
    # @param _output The task's return value.
    # @param thread_error The error raised by the task, if any.
    #: (Time _time, untyped _output, Exception? thread_error) -> void
    def self.task_observer(_time, _output, thread_error) # :nodoc:
      return if !thread_error || thread_error.is_a?(Concurrent::CancelledOperationError)

      ActiveSupport::Notifications.instrument("systemd_watchdog_error.good_job", { error: thread_error })
      GoodJob._on_thread_error(thread_error)
    end

    # Indicates whether the service is actively notifying systemd's watchdog.
    #: () -> bool
    def notifying?
      @watchdog&.running? || false
    end

    # Notify systemd that the process is ready. If the service is configured in
    # systemd to use the watchdog, this will also start pinging the watchdog.
    #: () -> void
    def start
      GoodJob::SdNotify.ready
      run_watchdog
    end

    # Notify systemd that the process is stopping, without stopping the watchdog.
    # Useful when the shutdown is driven elsewhere and the process only needs to
    # tell systemd that it has begun; calling it more than once, or calling
    # {#stop} afterwards, only notifies systemd once.
    #: () -> void
    def stopping
      return if @stopping

      @stopping = true
      GoodJob::SdNotify.stopping
    end

    # Notify systemd that the process is stopping and stop pinging the watchdog
    # if currently doing so. If given a block, it will wait for the block to
    # complete before stopping watchdog notifications, so systemd has a clear
    # indication when graceful shutdown started and finished.
    # @yield Runs before the watchdog stops.
    #: () ?{ () -> void } -> void
    def stop(&block)
      stopping

      yield if block

      @watchdog&.kill
      @watchdog&.wait_for_termination
    end

    private

    # Starts pinging the watchdog if systemd has enabled it.
    # @return Whether the watchdog was started.
    #: () -> bool
    def run_watchdog
      return false unless GoodJob::SdNotify.watchdog?

      # Systemd recommends pinging the watchdog at half the configured interval:
      # https://www.freedesktop.org/software/systemd/man/sd_watchdog_enabled.html
      interval = watchdog_interval / 2

      ActiveSupport::Notifications.instrument("systemd_watchdog_start.good_job", { interval: interval })
      @watchdog = Concurrent::TimerTask.execute(execution_interval: interval) do
        GoodJob::SdNotify.watchdog
      end
      @watchdog.add_observer(self.class, :task_observer)

      true
    end

    # The watchdog interval configured by systemd.
    # @return The interval in seconds, or 0.0 if the watchdog is not enabled.
    #: () -> Float
    def watchdog_interval
      return 0.0 unless GoodJob::SdNotify.watchdog?

      Integer(ENV.fetch('WATCHDOG_USEC')) / 1_000_000.0
    end
  end
end
