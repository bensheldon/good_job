# typed: true
# frozen_string_literal: true

module GoodJob
  class MetricsController < ApplicationController
    # Renders the record counts shown in the primary navigation as JSON.
    #: () -> void
    def primary_nav
      jobs_count = GoodJob::Job.count
      batches_count = GoodJob::BatchRecord.all.size
      cron_entries = GoodJob::CronEntry.all
      cron_entries_count = cron_entries.size
      cron_entries_enabled_count = GoodJob::Setting.cron_keys_enabled(
        cron_entries.map { |entry| [entry.key, entry.enabled_by_default?] }
      ).values.count(true)
      cron_entries_paused_count = cron_entries_count - cron_entries_enabled_count
      pauses_count = GoodJob::Setting.paused.values.sum(&:count)
      processes_count = GoodJob::Process.active.count
      discarded_count = GoodJob::Job.discarded.count

      render json: {
        jobs_count: helpers.number_to_human(jobs_count),
        batches_count: helpers.number_to_human(batches_count),
        cron_entries_count: helpers.number_to_human(cron_entries_count),
        cron_entries_enabled_count: helpers.number_to_human(cron_entries_enabled_count),
        cron_entries_paused_count: helpers.number_to_human(cron_entries_paused_count),
        pauses_count: helpers.number_to_human(pauses_count),
        processes_count: helpers.number_to_human(processes_count),
        discarded_count: helpers.number_to_human(discarded_count),
      }
    end

    # Renders the count of jobs in each state as JSON.
    #: () -> void
    def job_status
      @filter = JobsFilter.new(params)

      render json: @filter.states.transform_values { |count| helpers.number_with_delimiter(count) }
    end
  end
end
