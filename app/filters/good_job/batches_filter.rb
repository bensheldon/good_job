# typed: true
# frozen_string_literal: true

module GoodJob
  class BatchesFilter < BaseFilter
    # Count the jobs in a batch.
    # @param batch The batch record.
    # @return The number of jobs in the batch.
    #: (GoodJob::BatchRecord batch) -> Integer
    def job_count(batch)
      job_counts.fetch(batch.id, 0)
    end

    # Batches are not filtered, so this returns the base query.
    # @param _filtered_params Ignored.
    #: (?ActionController::Parameters _filtered_params) -> ActiveRecord::Relation
    def filtered_query(_filtered_params = params)
      base_query
    end

    # The query used to load the records for display.
    #: () -> ActiveRecord::Relation
    def query_for_records
      base_query
    end

    # The query to use when no base query is given.
    #: () -> ActiveRecord::Relation
    def default_base_query
      GoodJob::BatchRecord.all
    end

    private

    # Job counts for the displayed batches, keyed by batch ID.
    #: () -> Hash[String, Integer]
    def job_counts
      @_job_counts ||= GoodJob::Job.where(batch_id: records.map(&:id)).group(:batch_id).count
    end
  end
end
