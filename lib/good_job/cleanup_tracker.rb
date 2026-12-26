# typed: true
# frozen_string_literal: true

module GoodJob # :nodoc:
  # Tracks thresholds for cleaning up old jobs.
  class CleanupTracker
    # @return Seconds between cleanups, +false+ to disable, or -1 to always run.
    #: Integer | false | nil
    attr_accessor :cleanup_interval_seconds

    # @return Jobs between cleanups, +false+ to disable, or -1 to always run.
    #: Integer | false | nil
    attr_accessor :cleanup_interval_jobs

    # @return Number of jobs since the last cleanup.
    #: Integer
    attr_accessor :job_count

    # @return Time of the last cleanup.
    #: ActiveSupport::TimeWithZone | Time
    attr_accessor :last_at

    # @param cleanup_interval_seconds Seconds between cleanups, +false+ to disable, or -1 to always run.
    # @param cleanup_interval_jobs Jobs between cleanups, +false+ to disable, or -1 to always run.
    # @raise ArgumentError If either interval is +0+.
    #: (?cleanup_interval_seconds: Integer | false | nil, ?cleanup_interval_jobs: Integer | false | nil) -> void
    def initialize(cleanup_interval_seconds: false, cleanup_interval_jobs: false)
      raise ArgumentError, "Do not use `0` for cleanup intervals. Use `false` to disable, or -1 to always run" if cleanup_interval_seconds == 0 || cleanup_interval_jobs == 0 # rubocop:disable Style/NumericPredicate

      self.cleanup_interval_seconds = cleanup_interval_seconds
      self.cleanup_interval_jobs = cleanup_interval_jobs

      reset
    end

    # Increments job count.
    #: -> Integer
    def increment
      self.job_count += 1
    end

    # Whether a cleanup should be run.
    #: -> bool
    def cleanup?
      interval_jobs = cleanup_interval_jobs
      interval_seconds = cleanup_interval_seconds
      (interval_jobs && job_count > interval_jobs) ||
        (interval_seconds && last_at < Time.current - interval_seconds) ||
        false
    end

    # Resets the counters.
    #: -> void
    def reset
      self.job_count = 0
      self.last_at = Time.current
    end
  end
end
