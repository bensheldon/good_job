# typed: true
# frozen_string_literal: true

module GoodJob
  # Lists and manages jobs in the Dashboard.
  class JobsController < GoodJob::ApplicationController
    DISCARD_MESSAGE = "Discarded through dashboard"
    FORCE_DISCARD_MESSAGE = "Force discarded through dashboard"

    ACTIONS = {
      discard: "discarded",
      reschedule: "rescheduled",
      retry: "retried",
      destroy: "destroyed",
    }.freeze

    rescue_from GoodJob::Job::AdapterNotGoodJobError,
                GoodJob::Job::ActionForStateMismatchError,
                with: :redirect_on_error

    # List jobs.
    #: -> void
    def index
      @filter = JobsFilter.new(params)
    end

    # Discard, reschedule, retry, or destroy many jobs at once.
    # @raise [ActionController::BadRequest] if the mass action is not valid.
    #: -> void
    def mass_update
      mass_action = params.fetch(:mass_action, "").to_sym
      raise ActionController::BadRequest, "#{mass_action} is not a valid mass action" unless mass_action.in?(ACTIONS.keys)

      jobs = if params[:all_job_ids]
               JobsFilter.new(params).filtered_query
             else
               job_ids = params.fetch(:job_ids, [])
               Job.where(active_job_id: job_ids)
             end

      processed_jobs = jobs.map do |job|
        case mass_action
        when :discard
          job.discard_job(DISCARD_MESSAGE)
        when :reschedule
          job.reschedule_job
        when :retry
          use_original_locale { job.retry_job }
        when :destroy
          job.destroy_job
        end

        job
      rescue GoodJob::Job::ActiveJobDeserializationError,
             GoodJob::Job::ActionForStateMismatchError,
             GoodJob::AdvisoryLockable::RecordAlreadyAdvisoryLockedError
        nil
      end.compact

      # TODO: Put these messages through I18n
      notice = if processed_jobs.any?
                 "Successfully #{ACTIONS[mass_action]} #{processed_jobs.count} #{'job'.pluralize(processed_jobs.count)}"
               else
                 "No jobs were #{ACTIONS[mass_action]}"
               end

      redirect_back(fallback_location: jobs_path, notice: notice, status: :see_other)
    end

    # Show a single job and its executions.
    #: -> void
    def show
      @job = Job.includes(:executions).includes_advisory_locks.find(params[:id])
      @concurrency_claims = ConcurrencyClaim.table_exists? ? @job.concurrency_claims.to_a.sort_by(&:created_at) : []
    end

    # Discard a job.
    #: -> void
    def discard
      @job = Job.find(params[:id])
      @job.discard_job(DISCARD_MESSAGE)
      redirect_back(fallback_location: jobs_path, notice: t(".notice"), status: :see_other)
    end

    # Discard a job, even while it is running.
    #: -> void
    def force_discard
      @job = Job.find(params[:id])
      @job.force_discard_job(FORCE_DISCARD_MESSAGE)
      redirect_back(fallback_location: jobs_path, notice: t(".notice"), status: :see_other)
    end

    # Reschedule a job to run now.
    #: -> void
    def reschedule
      @job = Job.find(params[:id])
      @job.reschedule_job
      redirect_back(fallback_location: jobs_path, notice: t(".notice"), status: :see_other)
    end

    # Retry a discarded job.
    #: -> void
    def retry
      @job = Job.find(params[:id])
      use_original_locale { @job.retry_job }
      redirect_back(fallback_location: jobs_path, notice: t(".notice"), status: :see_other)
    end

    # Destroy a job.
    #: -> void
    def destroy
      @job = Job.find(params[:id])
      @job.destroy_job
      redirect_to jobs_path, notice: t(".notice"), status: :see_other
    end

    # Redirect to the jobs page.
    #: -> void
    def redirect_to_index
      # Redirect to the jobs page, maintaining query parameters. This is
      # necessary to support the `?poll=1` parameter that enables live polling.
      # But `locale` will be set by `default_url_options`.
      redirect_to jobs_path(request.query_parameters.except("locale"))
    end

    private

    #: (StandardError exception) -> void
    def redirect_on_error(exception)
      # TODO: Put these messages through I18n
      alert = case exception
              when GoodJob::Job::AdapterNotGoodJobError
                "Active Job Queue Adapter must be GoodJob."
              when GoodJob::Job::ActionForStateMismatchError
                "Job is not in an appropriate state for this action."
              when GoodJob::Job::ActiveJobDeserializationError
                "Active Job data could not be deserialized."
              else
                exception.to_s
              end
      redirect_back(fallback_location: jobs_path, alert: alert, status: :see_other)
    end
  end
end
