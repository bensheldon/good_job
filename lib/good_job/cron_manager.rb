# typed: true
# frozen_string_literal: true

require "concurrent/errors"
require "concurrent/future"
require "concurrent/hash"
require "concurrent/scheduled_task"
require "fugit"

module GoodJob # :nodoc:
  #
  # CronManagers enqueue jobs on a repeating schedule.
  #
  class CronManager
    include InstanceRegistry

    # Task observer for cron task
    # @param time The time the task completed.
    # @param output The value returned by the task.
    # @param thread_error An error raised by the task.
    #: (Time time, untyped output, Exception? thread_error) -> void
    def self.task_observer(time, output, thread_error) # rubocop:disable Lint/UnusedMethodArgument
      return if thread_error.is_a? Concurrent::CancelledOperationError

      GoodJob._on_thread_error(thread_error) if thread_error
    end

    # Execution configuration to be scheduled
    # @return [Array<CronEntry>]
    attr_reader :cron_entries

    # Create a new CronManager.
    # @param cron_entries The cron entries to schedule.
    # @param start_on_initialize Whether to start scheduling immediately.
    # @param graceful_restart_period How far back to enqueue jobs that were missed while restarting.
    # @param executor The executor that runs the scheduled tasks.
    #: (?Array[GoodJob::CronEntry] cron_entries, ?start_on_initialize: bool, ?graceful_restart_period: ActiveSupport::Duration?, ?executor: Concurrent::ExecutorService) -> void
    def initialize(cron_entries = [], start_on_initialize: false, graceful_restart_period: nil, executor: Concurrent.global_io_executor)
      @executor = executor
      @running = false
      @cron_entries = cron_entries
      @tasks = Concurrent::Hash.new
      @graceful_restart_period = graceful_restart_period

      start if start_on_initialize
      register_instance
    end

    # Schedule tasks that will enqueue jobs based on their schedule
    #: -> void
    def start
      register_instance
      ActiveSupport::Notifications.instrument("cron_manager_start.good_job", cron_entries: cron_entries) do
        @running = true
        graceful_restart = graceful_restart?
        cron_entries.each do |cron_entry|
          create_task(cron_entry)
          create_graceful_tasks(cron_entry) if graceful_restart
        end
      end
    end

    # Stop/cancel any scheduled tasks
    # @param timeout Unused but retained for compatibility
    #: (?timeout: Numeric?) -> void
    def shutdown(timeout: nil) # rubocop:disable Lint/UnusedMethodArgument
      @running = false
      @tasks.each_value(&:cancel)
      @tasks.clear
    end

    # Stop and restart
    # @param timeout Unused but retained for compatibility
    #: (?timeout: Numeric?) -> void
    def restart(timeout: nil) # rubocop:disable Lint/UnusedMethodArgument
      shutdown
      start
    end

    # Tests whether the manager is running.
    #: -> bool
    def running?
      @running
    end

    # Tests whether the manager is shutdown.
    #: -> bool
    def shutdown?
      !running?
    end

    # Enqueues a scheduled task
    # @param cron_entry the CronEntry object to schedule
    # @param at Time to run the task. Used to reschedule it after clock drift or other inaccuracy.
    # @param previously_at The last in-memory time that the cron task was scheduled to run.
    #: (GoodJob::CronEntry cron_entry, ?at: (Time | ActiveSupport::TimeWithZone)?, ?previously_at: (Time | ActiveSupport::TimeWithZone)?) -> void
    def create_task(cron_entry, at: nil, previously_at: nil)
      cron_at = at || cron_entry.next_at(previously_at: previously_at)
      return unless cron_at

      # ScheduledTask runs immediately if delay is <= 0.01; avoid ever scheduling the task before the intended time
      # https://github.com/ruby-concurrency/concurrent-ruby/blob/56227a4c3ebdd53b8b0976eb8296ceb7a093496f/lib/concurrent-ruby/concurrent/executor/timer_set.rb#L97
      seconds_until_cron_at = (cron_at - Time.current).to_f
      delay = seconds_until_cron_at <= 0 ? 0.0 : [seconds_until_cron_at, 0.02].max

      future = Concurrent::ScheduledTask.new(delay, args: [self, cron_entry, cron_at, previously_at], executor: @executor) do |thr_manager, thr_cron_entry, thr_cron_at|
        if thr_cron_at && thr_cron_at > Time.current
          # If clock drift or other inaccuracy, reschedule the task again
          thr_manager.create_task(thr_cron_entry, at: thr_cron_at, previously_at: previously_at)
        else
          # Re-schedule the next cron task before executing the current task
          thr_manager.create_task(thr_cron_entry, previously_at: thr_cron_at)

          Rails.application.executor.wrap do
            cron_entry.enqueue(thr_cron_at) if thr_cron_entry.enabled?
          end
        end
      end

      @tasks[cron_entry.key] = future
      future.add_observer(self.class, :task_observer)
      future.execute
    end

    # Uses the graceful restart period to re-enqueue jobs that were scheduled to run during the period.
    # The existing uniqueness logic should ensure this does not create duplicate jobs.
    # @param cron_entry the CronEntry object to schedule
    #: (GoodJob::CronEntry cron_entry) -> void
    def create_graceful_tasks(cron_entry)
      return unless @graceful_restart_period

      started_at = Time.current
      future = Concurrent::Future.new(args: [self, cron_entry, started_at], executor: @executor) do |thr_manager, thr_cron_entry, thr_started_at|
        # Resume after the last job from before starting, so that times which already have a job aren't attempted again
        last_cron_at = Rails.application.executor.wrap { thr_cron_entry.jobs.where(cron_at: ..thr_started_at).maximum(:cron_at) }
        time_period = [thr_started_at - @graceful_restart_period, last_cron_at].compact.max..thr_started_at

        thr_cron_entry.within(time_period).each do |cron_at|
          break unless thr_manager.running?

          Rails.application.executor.wrap do
            thr_cron_entry.enqueue(cron_at) if thr_cron_entry.enabled?
          end
        end
      end

      future.add_observer(self.class, :task_observer)
      future.execute
    end

    private

    # @return Whether a graceful restart period is set and job records are preserved.
    #: -> bool
    def graceful_restart?
      return false unless @graceful_restart_period

      # These settings delete successfully finished jobs, so the unique index can't prevent re-enqueuing them.
      # A lambda can't be checked in advance; like running cron on multiple processes, it must preserve cron jobs.
      preserve = GoodJob.preserve_job_records
      if [false, :on_unhandled_error].include?(preserve)
        GoodJob.logger.warn("GoodJob is ignoring cron_graceful_restart_period because GoodJob.preserve_job_records is #{preserve.inspect}; cron-created job records must be preserved to avoid re-enqueuing jobs that already ran.")
        return false
      end

      true
    end
  end
end
