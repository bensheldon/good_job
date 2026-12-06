# typed: true
# frozen_string_literal: true

module GoodJob
  module ActiveJobExtensions
    # Gives jobs access to the batch they belong to.
    # @requires_ancestor: ActiveJob::Base
    module Batches
      extend ActiveSupport::Concern

      included do
        #: self as singleton(ActiveJob::Base)
        before_enqueue do |job|
          GoodJob.logger.debug("#{job.class} was enqueued within a batch or bulk capture block but is not using the GoodJob Adapter; the job will not appear in GoodJob.") if (GoodJob::Bulk.current_buffer || GoodJob::Batch.current_batch_id) && !job.class.queue_adapter.is_a?(GoodJob::Adapter)
        end
      end

      # The batch that this job belongs to, if any.
      # The batch is only available while the job is performing.
      # @return The batch, or +nil+ if the job is not performing in a batch.
      #: () -> GoodJob::Batch?
      def batch
        current_job = CurrentThread.job
        return @_batch unless current_job && current_job.active_job_id == job_id

        @_batch = nil if @_batch&.id != current_job.batch_id
        @_batch ||= current_job.reload_batch&.to_batch
      end
      alias batch? batch
    end
  end
end
