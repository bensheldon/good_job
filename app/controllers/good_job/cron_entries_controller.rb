# typed: true
# frozen_string_literal: true

module GoodJob
  # Lists and manages cron entries in the Dashboard.
  class CronEntriesController < GoodJob::ApplicationController
    # List cron entries.
    #: -> void
    def index
      @cron_entries = CronEntry.all
      @last_jobs = CronEntry.last_jobs_by_key(@cron_entries)
      @enabled_states = GoodJob::Setting.cron_keys_enabled(
        @cron_entries.map { |entry| [entry.key, entry.enabled_by_default?] }
      )
    end

    # Show a cron entry and its jobs.
    #: -> void
    def show
      @cron_entry = CronEntry.find(params[:cron_key])
      @jobs_filter = JobsFilter.new(params, @cron_entry.jobs)
    end

    # Enqueue a job for a cron entry now.
    #: -> void
    def enqueue
      @cron_entry = CronEntry.find(params[:cron_key])
      enqueued = use_original_locale { @cron_entry.enqueue(Time.current) }
      message = enqueued ? { notice: t(".notice") } : { alert: t(".alert") }
      redirect_back(fallback_location: cron_entries_path, flash: message, status: :see_other)
    end

    # Enable a cron entry.
    #: -> void
    def enable
      @cron_entry = CronEntry.find(params[:cron_key])
      @cron_entry.enable
      redirect_back(fallback_location: cron_entries_path, notice: t(".notice"), status: :see_other)
    end

    # Disable a cron entry.
    #: -> void
    def disable
      @cron_entry = CronEntry.find(params[:cron_key])
      @cron_entry.disable
      redirect_back(fallback_location: cron_entries_path, notice: t(".notice"), status: :see_other)
    end
  end
end
