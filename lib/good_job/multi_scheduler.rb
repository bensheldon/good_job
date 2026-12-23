# typed: true
# frozen_string_literal: true

module GoodJob
  # Delegates the interface of a single {Scheduler} to multiple Schedulers.
  class MultiScheduler
    # Creates MultiScheduler from a GoodJob::Configuration instance.
    # @param configuration The configuration that lists the queues and thread counts.
    # @param capsule The capsule that the schedulers belong to.
    # @param warm_cache_on_initialize Whether the schedulers warm their cache when they start.
    # @return A MultiScheduler with one scheduler for each queue group.
    #: (GoodJob::Configuration configuration, ?capsule: GoodJob::Capsule, ?warm_cache_on_initialize: bool) -> GoodJob::MultiScheduler
    def self.from_configuration(configuration, capsule: GoodJob.capsule, warm_cache_on_initialize: false)
      # Flattened, because a +|+ subprocess boundary means nothing to the queue parser.
      schedulers = configuration.flattened_queue_string.split(';').map(&:strip).map do |queue_string_and_max_threads|
        queue_string, max_threads = queue_string_and_max_threads.split(':').map { |str| str.strip.presence }
        queue_string ||= '*' # e.g. ":5" is the same as "*:5"
        max_threads = (max_threads || configuration.threads).to_i

        job_performer = GoodJob::JobPerformer.new(queue_string, capsule: capsule)
        GoodJob::Scheduler.new(
          job_performer,
          max_threads: max_threads,
          max_cache: configuration.max_cache,
          warm_cache_on_initialize: warm_cache_on_initialize,
          cleanup_interval_seconds: configuration.cleanup_interval_seconds,
          cleanup_interval_jobs: configuration.cleanup_interval_jobs,
          lower_thread_priority: configuration.lower_thread_priority
        )
      end

      new(schedulers)
    end

    # List of the scheduler delegates.
    #: Array[GoodJob::Scheduler]
    attr_reader :schedulers

    # @param schedulers The schedulers to delegate to.
    #: (Array[GoodJob::Scheduler] schedulers) -> void
    def initialize(schedulers)
      @schedulers = schedulers
    end

    # Delegates to {Scheduler#running?}.
    #: () -> bool
    def running?
      schedulers.all?(&:running?)
    end

    # Delegates to {Scheduler#shutdown?}.
    #: () -> bool
    def shutdown?
      schedulers.all?(&:shutdown?)
    end

    # Delegates to {Scheduler#shutdown}.
    # @param timeout Seconds to wait for active jobs to finish. See {Scheduler#shutdown}.
    #: (?timeout: Numeric?) -> void
    def shutdown(timeout: -1)
      GoodJob._shutdown_all(schedulers, timeout: timeout)
    end

    # Delegates to {Scheduler#restart}.
    # @param timeout Seconds to wait for active jobs to finish. See {Scheduler#restart}.
    #: (?timeout: Numeric?) -> void
    def restart(timeout: -1)
      GoodJob._shutdown_all(schedulers, :restart, timeout: timeout)
    end

    # Delegates to {Scheduler#create_thread}.
    # @param state Contextual information for the schedulers. See {Scheduler#create_thread}.
    # @return Whether any scheduler started work. See {Scheduler#create_thread}.
    #: (?Hash[Symbol, untyped]? state) -> bool?
    def create_thread(state = nil)
      results = []

      if state && !state[:fanout]
        schedulers.any? do |scheduler|
          scheduler.create_thread(state).tap { |result| results << result }
        end
      else
        schedulers.each do |scheduler|
          results << scheduler.create_thread(state)
        end
      end

      if results.any?
        true
      elsif results.any?(false)
        false
      else # rubocop:disable Style/EmptyElse
        nil
      end
    end

    # Sets whether each scheduler lowers the priority of its threads.
    # @param value Whether to lower thread priority.
    #: (bool? value) -> void
    def lower_thread_priority=(value)
      schedulers.each do |scheduler|
        scheduler.lower_thread_priority = value
      end
    end

    # Combines the stats of every scheduler.
    # @return The stats of each scheduler, plus totals across them.
    #: () -> Hash[Symbol, untyped]
    def stats
      scheduler_stats = schedulers.map(&:stats)

      {
        schedulers: scheduler_stats,
        empty_executions_count: scheduler_stats.sum { |stats| stats.fetch(:empty_executions_count, 0) },
        errored_executions_count: scheduler_stats.sum { |stats| stats.fetch(:errored_executions_count, 0) },
        succeeded_executions_count: scheduler_stats.sum { |stats| stats.fetch(:succeeded_executions_count, 0) },
        total_executions_count: scheduler_stats.sum { |stats| stats.fetch(:total_executions_count, 0) },
        execution_at: scheduler_stats.map { |stats| stats.fetch(:execution_at, nil) }.compact.max,
        active_execution_thread_count: scheduler_stats.sum { |stats| stats.fetch(:active_threads, 0) },
        check_queue_at: scheduler_stats.map { |stats| stats.fetch(:check_queue_at, nil) }.compact.max,
      }
    end
  end
end
