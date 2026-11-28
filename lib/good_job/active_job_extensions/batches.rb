# typed: false
# frozen_string_literal: true

module GoodJob
  module ActiveJobExtensions
    module Batches
      extend ActiveSupport::Concern

      included do
        before_enqueue do |job|
          GoodJob.logger.debug("#{job.class} was enqueued within a batch or bulk capture block but is not using the GoodJob Adapter; the job will not appear in GoodJob.") if (GoodJob::Bulk.current_buffer || GoodJob::Batch.current_batch_id) && !job.class.queue_adapter.is_a?(GoodJob::Adapter)
        end
      end

      def batch
        current_job = CurrentThread.job

        # While this job is executing, follow its record because the job can move
        # itself into another batch. Afterwards, keep returning the last batch it read.
        # Reload the association, because Rails 6.1 keeps returning the previous batch
        # after the record's `batch_id` changes.
        executing = current_job && current_job.active_job_id == job_id
        @_batch = current_job.reload_batch&.to_batch if executing && @_batch&.id != current_job.batch_id

        @_batch
      end
      alias batch? batch
    end
  end
end
