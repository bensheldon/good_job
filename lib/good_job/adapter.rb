# typed: true
# frozen_string_literal: true

module GoodJob
  #
  # ActiveJob Adapter.
  #
  class Adapter
    include InstanceRegistry

    # Create a new Adapter.
    # @param execution_mode specifies how and where jobs should be executed. You can also set this with the environment variable +GOOD_JOB_EXECUTION_MODE+.
    #
    #  - +:inline+ executes jobs immediately in whatever process queued them (usually the web server process). This should only be used in test and development environments.
    #  - +:external+ causes the adapter to enqueue jobs, but not execute them. When using this option (the default for production environments), you'll need to use the command-line tool to actually execute your jobs.
    #  - +:async+ (or +:async_server+) executes jobs in separate threads within the Rails web server process (`bundle exec rails server`). It can be more economical for small workloads because you don't need a separate machine or environment for running your jobs, but if your web server is under heavy load or your jobs require a lot of resources, you should choose +:external+ instead.
    #    When not in the Rails web server, jobs will execute in +:external+ mode to ensure jobs are not executed within `rails console`, `rails db:migrate`, `rails assets:prepare`, etc.
    #  - +:async_all+ executes jobs in any Rails process.
    #
    #  The default value depends on the Rails environment:
    #
    #  - +development+: +:async:+
    #   -+test+: +:inline+
    #  - +production+ and all other environments: +:external+
    #
    # @param _capsule Capsule to use instead of {GoodJob.capsule}. An adapter with
    #   its own capsule cannot be made Ractor-shareable.
    #: (?execution_mode: Symbol?, ?_capsule: GoodJob::Capsule?) -> void
    def initialize(execution_mode: nil, _capsule: nil) # rubocop:disable Lint/UnderscorePrefixedVariableName
      @_execution_mode_override = execution_mode
      GoodJob::Configuration.validate_execution_mode(@_execution_mode_override) if @_execution_mode_override
      @_capsule = _capsule

      start_async if GoodJob.async_ready?
      register_instance
    end

    # Enqueues the ActiveJob job to be performed.
    # For use by Rails; you should generally not call this directly.
    # @param active_job the job to be enqueued from +#perform_later+
    # @return The enqueued job, +false+ if a cron job with the same key was already enqueued, or +nil+ if a {Bulk} captured the job.
    #: (ActiveJob::Base active_job) -> (GoodJob::Job | false)?
    def enqueue(active_job)
      enqueue_at(active_job, nil)
    end

    # @!visibility private
    # Enqueues an Active Job inside the current transaction, even if its class has enqueue_after_transaction_commit,
    # e.g. for batch callback jobs, whose deferred insert would race. Enqueue callbacks still run.
    # Active Job's raw_enqueue calls the job's own adapter's #enqueue or #enqueue_at, never this method.
    # @param active_job the job to enqueue
    # @param options the options ActiveJob::Base#enqueue takes, e.g. +queue:+ and +priority:+
    # @return the job, or +false+ if it was not enqueued, like ActiveJob::Base#enqueue
    #: (ActiveJob::Base active_job, ?Hash[Symbol, untyped] options) -> (ActiveJob::Base | false)
    def self._immediate_enqueue(active_job, options = {})
      return active_job.enqueue(options) unless GoodJob::Job.enqueue_after_commit?(active_job.class)

      active_job.set(options)
      # Skip EnqueueAfterTransactionCommit#raw_enqueue, which defers the insert, by calling Active Job's own.
      raw_enqueue = ActiveJob::Enqueuing.instance_method(:raw_enqueue)
      if ActiveJob::Enqueuing.private_method_defined?(:_raw_enqueue) # Rails 8.1+: raw_enqueue runs the enqueue callbacks
        raw_enqueue.bind_call(active_job)
      else # Rails 7.2, 8.0: enqueue runs the callbacks around raw_enqueue
        active_job.run_callbacks(:enqueue) { raw_enqueue.bind_call(active_job) }
      end
      active_job.successfully_enqueued? ? active_job : false
    end

    # Defines if enqueueing this job from inside an Active Record transaction
    # automatically defers the enqueue to after the transaction commit.
    #: -> bool
    def enqueue_after_transaction_commit?
      GoodJob.configuration.enqueue_after_transaction_commit
    end

    # Enqueues multiple ActiveJob instances at once
    # @param active_jobs jobs to be enqueued
    # @return number of jobs that were successfully enqueued, or +nil+ if a {Bulk} captured the jobs.
    #: (ActiveJob::Base | Array[ActiveJob::Base] active_jobs) -> Integer?
    def enqueue_all(active_jobs)
      active_jobs = Array(active_jobs)
      return 0 if active_jobs.empty?

      # If there is a currently open Bulk in the current thread, direct the
      # jobs there to (eventually) be enqueued using enqueue_all
      return if GoodJob::Bulk.capture(active_jobs, queue_adapter: self)

      Rails.application.executor.wrap do
        current_time = Time.current
        jobs = active_jobs.map do |active_job|
          GoodJob::Job.build_for_enqueue(active_job).tap do |job|
            job.scheduled_at = current_time if job.scheduled_at == job.created_at
            job.created_at = current_time
            job.updated_at = current_time
          end
        end

        lock_strategy = GoodJob::Job.effective_lock_strategy
        tracker_registered = false
        lock_id = nil

        if execute_inline?
          lock_id = register_tracker
          tracker_registered = true
        end

        begin
          inline_jobs = GoodJob::Job.transaction(requires_new: true, joinable: false) do
            results = if GoodJob::Ractors.main?
                        column_names = GoodJob::Job.column_names
                        job_attributes = jobs.map { |job| job.attributes.slice(*column_names) }
                        GoodJob::Job.insert_all(job_attributes, returning: %w[id active_job_id]) # rubocop:disable Rails/SkipsModelValidations
                      else
                        insert_individually(jobs)
                      end

            job_id_to_provider_job_id = results.to_h { |result| [result['active_job_id'], result['id']] }
            active_jobs.each do |active_job|
              active_job.provider_job_id = job_id_to_provider_job_id[active_job.job_id]
              active_job.successfully_enqueued = active_job.provider_job_id.present? if active_job.respond_to?(:successfully_enqueued=)
            end
            jobs.each do |job|
              job.instance_variable_set(:@new_record, false) if job_id_to_provider_job_id[job.active_job_id]
            end
            jobs = jobs.select(&:persisted?) # prune unpersisted jobs
            next [] unless execute_inline?

            jobs_to_inline = jobs.select { |job| (scheduled_at = job.scheduled_at).nil? || scheduled_at <= Time.current }
            if lock_strategy != :advisory && lock_id && jobs_to_inline.any?
              GoodJob::Job.where(id: jobs_to_inline.map(&:id)).update_all( # rubocop:disable Rails/SkipsModelValidations
                locked_by_id: lock_id, locked_at: current_time, lock_type: GoodJob::Job.lock_types[lock_strategy.to_s]
              )
              jobs_to_inline.each { |j| j.assign_attributes(locked_by_id: lock_id, locked_at: current_time, lock_type: lock_strategy) }
            end
            case lock_strategy
            when :advisory, :hybrid
              jobs_to_inline.each(&:advisory_lock!)
            end
            jobs_to_inline
          end

          if inline_jobs.any?
            deferred = InlineBuffer.defer?
            InlineBuffer.perform_now_or_defer do
              until inline_jobs.empty?
                inline_job = inline_jobs.shift
                perform_inline(inline_job, notify: deferred ? send_notify?(inline_job) : false, already_claimed: lock_strategy != :advisory, advisory_unlock: lock_strategy != :skiplocked)
              end
            ensure
              inline_jobs.each(&:advisory_unlock)
              unregister_tracker if tracker_registered
              tracker_registered = false
            end
          elsif tracker_registered
            unregister_tracker
            tracker_registered = false
          end
        rescue StandardError
          if tracker_registered
            unregister_tracker
            tracker_registered = false
          end
          raise
        end

        non_inline_jobs = if InlineBuffer.defer?
                            jobs - inline_jobs
                          else
                            jobs.reject(&:finished_at)
                          end
        if non_inline_jobs.any?
          job_id_to_active_jobs = active_jobs.index_by(&:job_id)
          non_inline_jobs.group_by(&:queue_name).each do |queue_name, jobs_by_queue|
            jobs_by_queue.group_by(&:scheduled_at).each do |scheduled_at, jobs_by_queue_and_scheduled_at|
              state = { queue_name: queue_name, count: jobs_by_queue_and_scheduled_at.size }
              state[:scheduled_at] = scheduled_at if scheduled_at

              executed_locally = execute_async? && create_capsule_thread(state)
              unless executed_locally
                state[:count] = jobs_by_queue_and_scheduled_at.count { |job| send_notify?(job_id_to_active_jobs[job.active_job_id]) }
                Notifier.notify(state) unless state[:count].zero?
              end
            end
          end
        end
      end

      active_jobs.count(&:provider_job_id)
    end

    # Enqueues an ActiveJob job to be run at a specific time.
    # For use by Rails; you should generally not call this directly.
    # @param active_job the job to be enqueued from +#perform_later+
    # @param timestamp the epoch time to perform the job
    # @return The enqueued job, +false+ if a cron job with the same key was already enqueued, or +nil+ if a {Bulk} captured the job.
    #: (ActiveJob::Base active_job, Numeric? timestamp) -> (GoodJob::Job | false)?
    def enqueue_at(active_job, timestamp)
      scheduled_at = timestamp ? Time.zone.at(timestamp) : nil

      # If there is a currently open Bulk in the current thread, direct the
      # job there to be enqueued using enqueue_all
      return if GoodJob::Bulk.capture(active_job, queue_adapter: self)

      Rails.application.executor.wrap do
        will_execute_inline = execute_inline? && (scheduled_at.nil? || scheduled_at <= Time.current)
        will_retry_inline = will_execute_inline && CurrentThread.job&.active_job_id == active_job.job_id && !CurrentThread.retry_now

        if will_retry_inline
          job = GoodJob::Job.enqueue(
            active_job,
            scheduled_at: scheduled_at
          )
        elsif will_execute_inline
          lock_strategy = GoodJob::Job.effective_lock_strategy
          lock_id = register_tracker
          # Unregistered by whichever of the deferred block or the rescue runs first
          tracker_registered = Concurrent::AtomicBoolean.new(true)
          begin
            job = case lock_strategy
                  when :skiplocked
                    GoodJob::Job.enqueue(active_job, scheduled_at: scheduled_at, lock_id: lock_id, lock_type: :skiplocked)
                  when :hybrid
                    GoodJob::Job.enqueue(active_job, scheduled_at: scheduled_at, lock_id: lock_id, lock_type: :hybrid, create_with_advisory_lock: true)
                  else
                    GoodJob::Job.enqueue(active_job, scheduled_at: scheduled_at, create_with_advisory_lock: true)
                  end
            InlineBuffer.perform_now_or_defer do
              perform_inline(job, notify: send_notify?(active_job), already_claimed: lock_strategy != :advisory, advisory_unlock: lock_strategy != :skiplocked) if job
            ensure
              unregister_tracker if tracker_registered.make_false
            end
          rescue StandardError
            unregister_tracker if tracker_registered.make_false
            raise
          end
        else
          job = GoodJob::Job.enqueue(
            active_job,
            scheduled_at: scheduled_at
          )

          if job
            executed_locally = execute_async? && create_capsule_thread(job.job_state)
            Notifier.notify(job.job_state) if !executed_locally && send_notify?(active_job)
          end
        end

        job
      end
    end

    # Whether the current job execution thread is shutting down or the current job
    # is paused. This is intended to be called from within the context of a
    # performing job. Jobs can call this while performing via
    # `queue_adapter.stopping?` to support job continuations/iterations.
    # Each call may query the database to check whether the job was force discarded.
    # @param active_job The job to check for a pause.
    # @return +:stopping+, +:force_discarded+, whether the job is paused, or +false+.
    #: (?ActiveJob::Base? active_job) -> (Symbol | bool)
    def stopping?(active_job = nil)
      return :stopping if GoodJob.current_thread_shutting_down?
      return :force_discarded if current_job_force_discarded?
      return GoodJob::Setting.paused?(active_job: active_job) if GoodJob.configuration.enable_pauses && active_job

      false
    end

    # Shut down the thread pool executors.
    # @param timeout Seconds to wait for active threads.
    #   * +nil+ trigger a shutdown but not wait for it to complete.
    #   * +-1+ wait until the shutdown is complete.
    #   * +0+ immediately shutdown and stop any threads.
    #   * A positive number will wait that many seconds before stopping any remaining active threads.
    #: (?timeout: Numeric | Module | nil) -> void
    def shutdown(timeout: NONE)
      capsule.shutdown(timeout: timeout)
    end

    # This adapter's execution mode
    #: -> Symbol?
    def execution_mode
      @_execution_mode_override || GoodJob.configuration.execution_mode
    end

    # Whether in +:async+ execution mode.
    #: -> bool?
    def execute_async?
      execution_mode == :async_all ||
        (execution_mode.in?([:async, :async_server]) && GoodJob.configuration.in_webserver?)
    end

    # Whether in +:external+ execution mode.
    #: -> bool?
    def execute_externally?
      execution_mode.nil? ||
        execution_mode == :external ||
        (execution_mode.in?([:async, :async_server]) && !GoodJob.configuration.in_webserver?)
    end

    # Whether in +:inline+ execution mode.
    #: -> bool
    def execute_inline?
      execution_mode == :inline
    end

    # Start async executors
    #: -> void
    def start_async
      return unless execute_async?

      capsule.start
      capsule.lower_thread_priority = true if GoodJob.configuration.lower_thread_priority.in?([true, nil])
    end

    # Whether the async executors are running
    #: -> bool
    def async_started?
      GoodJob::Ractors.on_main(self) { capsule.running? }
    end

    # Adapters are retained until Rails has initialized so that async adapters can be started.
    # @return Whether Rails has initialized.
    #: -> bool
    def prunable?
      GoodJob.async_ready?
    end

    private

    # Whether the job being performed on this thread was force discarded, e.g. from the Dashboard.
    # A job isn't finished until it stops performing, so if its record is finished it was discarded elsewhere.
    # Doesn't reload the job or assign +finished_at+ to it, because retrying the job would
    # then save +finished_at: nil+ and undo the discard.
    #: -> bool
    def current_job_force_discarded?
      job = CurrentThread.job
      return false unless job
      return true if job.finished_at

      GoodJob::Job.uncached { GoodJob::Job.where(id: job.id).pick(:finished_at) }.present?
    end

    # The capsule is resolved on each use (rather than stored) so the adapter
    # remains Ractor-shareable. Only call from the main Ractor.
    #: -> GoodJob::Capsule
    def capsule
      @_capsule || GoodJob.capsule
    end

    # Create a thread for the job on the capsule.
    # The capsule is not Ractor-shareable, so it is always used on the main Ractor.
    # @param state The job state to pass to the scheduler.
    # @return Whether the capsule started work. See {Scheduler#create_thread}.
    #: (Hash[Symbol, untyped] state) -> bool?
    def create_capsule_thread(state)
      job_state = GoodJob::Ractors.main? ? state : GoodJob::Ractors.make_shareable(state.dup)
      GoodJob::Ractors.on_main(self) { capsule.create_thread(job_state) }
    end

    # Register the adapter with the capsule tracker.
    # @return The tracker's lock ID.
    #: -> String?
    def register_tracker
      GoodJob::Ractors.on_main(self) do
        tracker = capsule.tracker
        tracker.register
        tracker.id_for_lock
      end
    end

    # Unregister the adapter from the capsule tracker.
    #: -> void
    def unregister_tracker
      GoodJob::Ractors.on_main(self) { capsule.tracker.unregister }
    end

    # The capsule tracker's lock ID.
    #: -> String?
    def tracker_id_for_lock
      GoodJob::Ractors.on_main(self) { capsule.tracker.id_for_lock }
    end

    # Insert jobs one at a time and skip duplicates.
    # Active Record does not support +insert_all+ outside of the main Ractor.
    # @param jobs The jobs to insert.
    # @return The +id+ and +active_job_id+ of each inserted job.
    #: (Array[GoodJob::Job] jobs) -> Array[Hash[String, String?]]
    def insert_individually(jobs)
      jobs.filter_map do |job|
        GoodJob::Job.transaction(requires_new: true) { job.save!(validate: false) }
        { 'id' => job.id, 'active_job_id' => job.active_job_id }
      rescue ActiveRecord::RecordNotUnique
        nil
      end
    end

    # @param active_job The job to check. Jobs without {ActiveJobExtensions::NotifyOptions} always notify.
    # @return Whether to send a NOTIFY event for the job.
    #: (untyped active_job) -> bool
    def send_notify?(active_job)
      return false unless GoodJob.configuration.enable_listen_notify
      return true unless active_job.respond_to?(:good_job_notify)

      !(active_job.good_job_notify == false || (active_job.class.good_job_notify == false && active_job.good_job_notify.nil?))
    end

    # Perform a job in the current thread, then perform any retries that are due.
    # @param job the job to perform, which must be enqueued and advisory locked already
    # @param notify whether to send a NOTIFY event for a retried job
    # @param already_claimed whether the job is already locked by this process
    # @param advisory_unlock whether to release the advisory lock afterward
    # @raise [Exception] the unhandled error raised by the job, if any
    # @return The result of the last execution.
    #: (GoodJob::Job job, ?notify: bool, ?already_claimed: bool, ?advisory_unlock: bool) -> GoodJob::ExecutionResult
    def perform_inline(job, notify: true, already_claimed: false, advisory_unlock: true)
      result = job.perform(lock_id: tracker_id_for_lock, already_claimed: already_claimed)
      retried_job = result.retried_job #: GoodJob::Job?
      retry_at = retried_job&.scheduled_at #: ActiveSupport::TimeWithZone?
      while retried_job && retry_at && retry_at <= Time.current
        job = retried_job
        result = job.perform(lock_id: tracker_id_for_lock) # only skip lock-write on first iteration
        retried_job = result.retried_job #: GoodJob::Job?
        retry_at = retried_job&.scheduled_at
      end

      Notifier.notify(retried_job.job_state) if notify && retried_job && retry_at && retry_at > Time.current
      result
    ensure
      job.advisory_unlock if advisory_unlock
      job.run_callbacks(:perform_unlocked)

      raise result.unhandled_error if result&.unhandled_error
    end
  end
end
