# typed: true
# frozen_string_literal: true

module GoodJob
  # Provides methods for determining the status of the
  # current job execution thread. This is useful for determining
  # whether to continue processing a job or to shut down gracefully.
  module ThreadStatus
    extend ActiveSupport::Concern

    # Class methods for checking the status of the current thread.
    module ClassMethods
      # Whether the current job execution thread is in a running state.
      #: -> bool
      def current_thread_running?
        scheduler = GoodJob::SafeState[:good_job_scheduler]
        scheduler ? scheduler.running? : true
      end

      # Whether the current job execution thread is shutting down
      # (the opposite of running). Returns +nil+ when the thread has no scheduler.
      #: -> bool?
      def current_thread_shutting_down?
        scheduler = GoodJob::SafeState[:good_job_scheduler]
        scheduler && !scheduler.running?
      end
    end
  end
end
