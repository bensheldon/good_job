# typed: true
# frozen_string_literal: true

module GoodJob
  # Filters jobs for display in the Dashboard.
  class JobsFilter < BaseFilter
    UUID_REGEX = /\A[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}\z/i

    # Jobs to display on the current page, with their concurrency claims preloaded.
    #: -> ActiveRecord::Relation
    def records
      @_records ||= begin
        records = super
        records = records.preload(:concurrency_claims) if GoodJob::ConcurrencyClaim.table_exists?
        records
      end
    end

    # Names of the job states to filter by.
    #: -> Array[String]
    def state_names
      %w[scheduled retried queued running succeeded discarded]
    end

    # Count of jobs in each state, ignoring the state filter.
    #: -> Hash[String, Integer]
    def states
      @_states ||= begin
        query = filtered_query(params.except(:state))
        {
          'scheduled' =>  query.scheduled.count,
          'retried' => query.retried.count,
          'queued' => query.queued.count,
          'running' => query.running.count,
          'succeeded' => succeeded_count(query),
          'discarded' => query.discarded.count,
        }
      end
    end

    # Jobs that match the filter parameters.
    # @param filter_params Filter parameters. Defaults to the request parameters.
    #: (?ActionController::Parameters filter_params) -> GoodJob::Job::PrivateRelation
    def filtered_query(filter_params = params)
      base_query
        .merge(filter_by_job_class(filter_params[:job_class]))
        .merge(filter_by_queue_name(filter_params[:queue_name]))
        .merge(filter_by_label(filter_params[:label]))
        .merge(filter_by_search_query(filter_params[:query]))
        .merge(filter_by_cron_key(filter_params[:cron_key]))
        .merge(filter_by_finished_since(filter_params[:finished_since]))
        .merge(filter_by_state(filter_params[:state]))
    end

    # Count of jobs that match the filter parameters.
    #: -> Integer
    def filtered_count
      @_filtered_count ||= if params[:state] == 'succeeded'
                             succeeded_count(filtered_query(params.except(:state)))
                           else
                             filtered_query.unscope(:select).count
                           end
    end

    # Column and direction to order jobs by, based on the state filter.
    #: -> Array[String]
    def ordered_by
      case params[:state]
      when "scheduled", "retried", "pending", "queued"
        %w[scheduled_at asc]
      when "running"
        %w[performed_at desc]
      when "finished", "discarded"
        %w[finished_at desc]
      else
        %w[created_at desc]
      end
    end

    private

    # Count of succeeded jobs computed as `total - (unfinished OR errored)`.
    # The complement set is typically tiny (< 1% of rows), and `index_good_jobs_on_unfinished_or_errored`
    # covers it exactly, so this is an index-only scan instead of a full-table scan through `succeeded`.
    # Clamped at 0 to guard against the two counts drifting across a concurrent insert burst.
    #: (ActiveRecord::Relation query) -> Integer
    def succeeded_count(query)
      base = query.unscope(:select)
      (base.count - base.where('finished_at IS NULL OR error IS NOT NULL').count).clamp(0..)
    end

    #: (String? job_class) -> (ActiveRecord::Relation | Hash[untyped, untyped])
    def filter_by_job_class(job_class)
      return {} if job_class.blank?

      GoodJob::Job.job_class(job_class)
    end

    #: (String? queue_name) -> (ActiveRecord::Relation | Hash[untyped, untyped])
    def filter_by_queue_name(queue_name)
      return {} if queue_name.blank?

      GoodJob::Job.where(queue_name: queue_name)
    end

    #: (String? label) -> (ActiveRecord::Relation | Hash[untyped, untyped])
    def filter_by_label(label)
      return {} if label.blank?

      GoodJob::Job.labeled(label)
    end

    #: (untyped query) -> (ActiveRecord::Relation | Hash[untyped, untyped])
    def filter_by_search_query(query)
      return {} unless query.is_a?(String)

      search_query = query.strip
      return {} if search_query.blank?

      if query_is_uuid_and_job_exists?(search_query)
        GoodJob::Job.where(active_job_id: search_query)
      else
        GoodJob::Job.search_text(search_query)
      end
    end

    #: (String? cron_key) -> (ActiveRecord::Relation | Hash[untyped, untyped])
    def filter_by_cron_key(cron_key)
      return {} if cron_key.blank?

      GoodJob::Job.where(cron_key: cron_key)
    end

    #: (String? since) -> (ActiveRecord::Relation | Hash[untyped, untyped])
    def filter_by_finished_since(since)
      return {} if since.blank?

      GoodJob::Job.where(finished_at: finished_since(since)..)
    end

    #: (String? state) -> (ActiveRecord::Relation | Hash[untyped, untyped])
    def filter_by_state(state)
      case state
      when 'discarded' then GoodJob::Job.discarded
      when 'succeeded' then GoodJob::Job.succeeded
      when 'retried'   then GoodJob::Job.retried
      when 'scheduled' then GoodJob::Job.scheduled
      when 'running'   then GoodJob::Job.running
      when 'queued'    then GoodJob::Job.queued
      else {}
      end
    end

    #: -> ActiveRecord::Relation
    def query_for_records
      filtered_query
    end

    #: -> ActiveRecord::Relation
    def default_base_query
      GoodJob::Job.all
    end

    #: (String? finished_since) -> ActiveSupport::TimeWithZone?
    def finished_since(finished_since)
      case finished_since
      when '1_hour_ago'
        1.hour.ago
      when '3_hours_ago'
        3.hours.ago
      when '24_hours_ago'
        24.hours.ago
      when '3_days_ago'
        3.days.ago
      when '7_days_ago'
        7.days.ago
      end
    end

    #: (String search_query) -> bool
    def query_is_uuid_and_job_exists?(search_query)
      @_query_is_uuid_and_job_exists ||= search_query.match?(UUID_REGEX) && base_query.exists?(active_job_id: search_query)
    end
  end
end
