# typed: true
# frozen_string_literal: true

require "active_support"
require "active_job"
require "active_job/queue_adapters"
require "active_model"
require "active_record"

require_relative "good_job/version"
require_relative "good_job/engine"
require_relative "good_job/ractors"

require_relative "good_job/instance_registry"
require_relative "good_job/adapter"
require_relative "good_job/adapter/inline_buffer"
require_relative "active_job/queue_adapters/good_job_adapter"
require_relative "good_job/active_job_extensions/batches"
require_relative "good_job/active_job_extensions/concurrency"
require_relative "good_job/interrupt_error"
require_relative "good_job/interrupted_error"
require_relative "good_job/active_job_extensions/interrupt_errors"
require_relative "good_job/active_job_extensions/labels"
require_relative "good_job/active_job_extensions/notify_options"

require_relative "good_job/bulk"
require_relative "good_job/callable"
require_relative "good_job/capsule"
require_relative "good_job/capsule_tracker"
require_relative "good_job/cleanup_tracker"
require_relative "good_job/cli"
require_relative "good_job/configuration"
require_relative "good_job/cron_manager"
require_relative "good_job/current_thread"
require_relative "good_job/daemon"
require_relative "good_job/dependencies"
require_relative "good_job/job_performer"
require_relative "good_job/job_performer/metrics"
require_relative "good_job/lifecycle_hooks"
require_relative "good_job/log_subscriber"
require_relative "good_job/multi_scheduler"
require_relative "good_job/notifier"
require_relative "good_job/poller"
require_relative "good_job/probe_server"
require_relative "good_job/probe_server/cluster_healthcheck_middleware"
require_relative "good_job/probe_server/healthcheck_middleware"
require_relative "good_job/probe_server/not_found_app"
require_relative "good_job/probe_server/simple_handler"
require_relative "good_job/probe_server/webrick_handler"
require_relative "good_job/safe_state"
require_relative "good_job/scheduler"
require_relative "good_job/shared_executor"
require_relative "good_job/subprocess"
require_relative "good_job/supervisor"
require_relative "good_job/systemd_service"
require_relative "good_job/thread_status"

# GoodJob is a multithreaded, Postgres-based, ActiveJob backend for Ruby on Rails.
#
# +GoodJob+ is the top-level namespace and exposes configuration attributes.
module GoodJob
  include GoodJob::Dependencies
  include GoodJob::ThreadStatus
  include GoodJob::LifecycleHooks

  # Built-in cluster lifecycle hooks. Inherited database connections must not be
  # shared across a fork, so they are discarded both in the supervisor before it
  # forks and in each subprocess before it boots; fresh connections are then
  # established lazily. Registered first so they run before any application hook.
  before_supervisor_fork { ActiveRecord::Base.connection_handler.clear_all_connections! }
  before_subprocess_boot { ActiveRecord::Base.connection_handler.clear_all_connections! }

  # Default, null, blank value placeholder.
  NONE = Module.new.freeze

  # Default logger for GoodJob; overridden by Rails.logger in Railtie.
  DEFAULT_LOGGER = ActiveSupport::TaggedLogging.new(ActiveSupport::Logger.new($stdout))

  # @!attribute [rw] active_record_parent_class
  #   @!scope class
  #   The ActiveRecord parent class inherited by +GoodJob::Job+ (default: +ActiveRecord::Base+).
  #   Use this when using multiple databases or other custom ActiveRecord configuration.
  #   @return [ActiveRecord::Base]
  #   @example Change the base class:
  #     GoodJob.active_record_parent_class = "CustomApplicationRecord"
  singleton_class.attr_accessor :active_record_parent_class
  self.active_record_parent_class = nil

  # @!attribute [rw] logger
  #   @!scope class
  #   The logger used by GoodJob (default: +Rails.logger+).
  #   Use this to redirect logs to a special location or file.
  #   @return [Logger, nil]
  #   @example Output GoodJob logs to a file:
  #     GoodJob.logger = ActiveSupport::TaggedLogging.new(ActiveSupport::Logger.new("log/my_logs.log"))
  singleton_class.attr_accessor :logger
  self.logger = DEFAULT_LOGGER

  # @!attribute [rw] preserve_job_records
  #   @!scope class
  #   Whether to preserve job records in the database after they have finished (default: +true+).
  #   If you want to preserve jobs for latter inspection, set this to +true+.
  #   If you want to preserve only jobs that finished with error for latter inspection, set this to +:on_unhandled_error+.
  #   If you want to preserve jobs based on the error event, set this to a lambda that takes the error_event argument.
  #   If you do not want to preserve jobs, set this to +false+.
  #   When using GoodJob's cron functionality, job records will be preserved for a brief time to prevent duplicate jobs.
  #   @example Preserve only jobs that were discarded
  #     GoodJob.preserve_job_records = ->(active_job, exception, error_event) { error_event == :discarded }
  #   @return [Boolean, Symbol, Proc, nil]
  singleton_class.attr_accessor :preserve_job_records
  self.preserve_job_records = true

  # @!attribute [rw] retry_on_unhandled_error
  #   @!scope class
  #   Whether to re-perform a job when a handled (rescued) error is raised to GoodJob (default: +false+).
  #   If +true+, causes jobs to be re-queued and retried if they raise an instance of a handled exception.
  #   If +false+, jobs will be discarded or marked as finished if they raise an instance of a handled exception.
  #   @see GoodJob.handled_exceptions
  #   @return [Boolean, nil]
  singleton_class.attr_accessor :retry_on_unhandled_error
  self.retry_on_unhandled_error = false

  # @!attribute [rw] handled_exceptions
  #   @!scope class
  #   Exception classes that GoodJob will rescue during job execution (default: +[StandardError]+).
  #   Accepts class objects or strings that will be constantized at runtime.
  #   Exceptions not in this list will propagate and crash the executing thread.
  #   @example Also rescue ScriptError
  #     GoodJob.handled_exceptions = [StandardError, NotImplementedError, ScriptError]
  #   @return [Array<Class, String>]
  singleton_class.attr_accessor :handled_exceptions
  self.handled_exceptions = [StandardError, NotImplementedError]

  # Resolved exception classes from {handled_exceptions}.
  #: () -> Array[Class]
  def self.handled_exception_classes
    handled_exceptions.map { |e| e.is_a?(String) ? e.constantize : e }
  end

  # @!attribute [rw] on_thread_error
  #   @!scope class
  #   This callable will be called when an exception reaches GoodJob (default: +nil+).
  #   It can be useful for logging errors to bug tracking services, like Sentry or Airbrake.
  #   @example Send errors to Sentry
  #     # config/initializers/good_job.rb
  #     GoodJob.on_thread_error = -> (exception) { Raven.capture_exception(exception) }
  #   @return [Proc, nil]
  singleton_class.attr_accessor :on_thread_error
  self.on_thread_error = nil

  # @!attribute [rw] configuration
  #   @!scope class
  #   Global configuration object for GoodJob.
  #   @return [GoodJob::Configuration, nil]
  singleton_class.attr_accessor :configuration
  self.configuration = GoodJob::Configuration.new({})

  # @!attribute [rw] capsule
  #   @!scope class
  #   Global/default execution capsule for GoodJob.
  #   @return [GoodJob::Capsule, nil]
  singleton_class.attr_accessor :capsule
  self.capsule = GoodJob::Capsule.new(configuration: configuration)

  # Called with exception when a GoodJob thread raises an exception
  # @param exception Exception that was raised
  #: (Exception exception) -> void
  def self._on_thread_error(exception)
    on_thread_error.call(exception) if on_thread_error.respond_to?(:call)
  end

  # Custom Active Record configuration that is class_eval'ed into +GoodJob::BaseRecord+
  # @param block Custom Active Record configuration
  #
  # @example
  #   GoodJob.configure_active_record do
  #     connects_to database: :special_database
  #   end
  #: () { () -> void } -> void
  def self.configure_active_record(&block)
    self._active_record_configuration = block
  end

  singleton_class.attr_accessor :_active_record_configuration
  self._active_record_configuration = nil

  # Makes GoodJob's global state Ractor-shareable so that jobs can be enqueued
  # and performed from non-main Ractors. Called automatically by
  # +Rails.application.ractorize!+ on Rails versions that support Ractors.
  # Background execution (capsules, schedulers, the notifier) remains on the
  # main Ractor.
  #: () -> void
  def self.ractorize!
    _load_record_schemas
    LogSubscriber.prepare_for_sharing
    Ractors.make_shareable(configuration.prepare_for_sharing)
    Ractors.make_shareable(handled_exceptions)
    Ractors.make_shareable(logger)
    self.preserve_job_records = Ractors.try_shareable_proc(preserve_job_records)
    self.on_thread_error = Ractors.try_shareable_proc(on_thread_error)
    _make_job_classes_shareable
  end

  # Concurrency and label settings are class attributes that may hold
  # user-provided procs; they are frozen in place on each job class.
  #: () -> void
  def self._make_job_classes_shareable
    attributes = %i[good_job_concurrency_config good_job_concurrency_rules good_job_labels]
    [ActiveJob::Base, *ActiveJob::Base.descendants].each do |job_class|
      attributes.each do |attribute|
        Ractors.try_make_shareable(job_class.public_send(attribute)) if job_class.respond_to?(attribute)
      end
    end
  end

  # Active Record schemas and GoodJob's database capability checks are
  # lazily loaded into class-level state, which can only be written from
  # the main Ractor.
  #: () -> void
  def self._load_record_schemas
    GoodJob::AdvisoryLockable.hash_function
    GoodJob::BaseRecord.descendants.each do |record_class|
      next if record_class.abstract_class?

      record_class.columns_hash # loads the schema; `load_schema` is private before Rails 7.1
      record_class.define_attribute_methods
    end
    GoodJob::Job.lock_type_column_exists?
    GoodJob::Job.supports_cte_materialization_specifiers?
    GoodJob::Job.database_supports_websearch_to_tsquery?
    GoodJob::BatchRecord.database_supports_websearch_to_tsquery?
  rescue ActiveRecord::ActiveRecordError => e
    logger&.warn("GoodJob could not load its database schema before ractorizing: #{e.message}")
  end

  # Stop executing jobs.
  # GoodJob does its work in pools of background threads.
  # When forking processes you should shut down these background threads before forking, and restart them after forking.
  # For example, you should use +shutdown+ and +restart+ when using async execution mode with Puma.
  # See the {file:README.md#executing-jobs-async--in-process} for more explanation and examples.
  # @param timeout Seconds to wait for actively executing jobs to finish
  #   * +nil+, the scheduler will trigger a shutdown but not wait for it to complete.
  #   * +-1+, the scheduler will wait until the shutdown is complete.
  #   * +0+, the scheduler will immediately shutdown and stop any active tasks.
  #   * +1..+, the scheduler will wait that many seconds before stopping any remaining active tasks.
  #: (?timeout: Numeric?) -> void
  def self.shutdown(timeout: -1)
    _shutdown_all(Capsule.instances, timeout: timeout)
  end

  # Tests whether jobs have stopped executing.
  # @return whether background threads are shut down
  #: () -> bool
  def self.shutdown?
    Capsule.instances.all?(&:shutdown?)
  end

  # Removes shut down instances (e.g. {GoodJob::Capsule}, {GoodJob::Scheduler}, {GoodJob::Notifier}) from their
  # class-level registries so they can be garbage collected. Shut down instances are otherwise retained so that
  # {.restart} can restart them; pruned instances will not be restarted by {.restart} unless started again directly.
  # This is useful in processes that repeatedly create and shut down capsules, such as test suites.
  #: () -> void
  def self.prune
    [Adapter, Capsule, CronManager, Notifier, Poller, Scheduler, SharedExecutor, CapsuleTracker].each(&:prune)
    nil
  end

  # Stops and restarts executing jobs.
  # GoodJob does its work in pools of background threads.
  # When forking processes you should shut down these background threads before forking, and restart them after forking.
  # For example, you should use +shutdown+ and +restart+ when using async execution mode with Puma.
  # See the {file:README.md#executing-jobs-async--in-process} for more explanation and examples.
  # @param timeout Seconds to wait for active threads to finish.
  #: (?timeout: Numeric) -> void
  def self.restart(timeout: -1)
    return if configuration.execution_mode != :async && configuration.in_webserver?

    _shutdown_all(Capsule.instances, :restart, timeout: timeout)
  end

  # Sends +#shutdown+ or +#restart+ to executable objects ({GoodJob::Notifier}, {GoodJob::Poller}, {GoodJob::Scheduler}, {GoodJob::MultiScheduler}, {GoodJob::CronManager}, {GoodJob::SharedExecutor})
  # @param executables Objects to shut down.
  # @param method_name Method to call, e.g. +:shutdown+ or +:restart+.
  # @param timeout Seconds to wait for actively executing jobs to finish.
  # @param after Objects to shut down after initial executables shut down.
  #: (Array[untyped] executables, ?Symbol method_name, ?timeout: Numeric?, ?after: Array[untyped]) -> void
  def self._shutdown_all(executables, method_name = :shutdown, timeout: -1, after: [])
    if timeout.is_a?(Numeric) && timeout.positive?
      # Begin shutting down every executable without waiting, so they all wind down concurrently.
      # This uses +shutdown+ even when restarting, because +restart+ does not accept a nil timeout.
      executables.each { |executable| executable.shutdown(timeout: nil) }

      stop_at = Time.current + timeout
      executables.each { |executable| executable.send(method_name, timeout: [stop_at - Time.current, 0].max) }
    else
      executables.each { |executable| executable.send(method_name, timeout: timeout) }
    end
    return unless after.any? && !timeout.nil?

    if stop_at
      after.each { |executable| executable.shutdown(timeout: [stop_at - Time.current, 0].max) }
    else
      after.each { |executable| executable.shutdown(timeout: timeout) }
    end
  end

  # Destroys preserved job and batch records.
  # By default, GoodJob destroys job records when the job is performed and this
  # method is not necessary. However, when `GoodJob.preserve_job_records = true`,
  # the jobs will be preserved in the database. This is useful when wanting to
  # analyze or inspect job performance.
  # If you are preserving job records this way, use this method regularly to
  # destroy old records and preserve space in your database.
  # @param older_than Succeeded jobs finished longer ago than this will be destroyed; +false+ keeps them.
  #   Defaults to the +cleanup_succeeded_jobs_after+ config option.
  # @param in_batches_of Number of records to delete in each query.
  # @param include_discarded Whether to destroy discarded jobs. +true+ destroys them even when they are configured to be kept forever.
  #   Defaults to +false+ when +cleanup_discarded_jobs_after+ is configured to keep them, otherwise +true+.
  # @param discarded_older_than Discarded jobs finished longer ago than this will be destroyed; +false+ keeps them.
  #   Has no effect when +include_discarded+ is +false+.
  #   Defaults to the +cleanup_discarded_jobs_after+ config option, or to +older_than+ when that is not set.
  # @return Number of job execution records and batches that were destroyed.
  #: (?older_than: (Numeric | ActiveSupport::Duration | false)?, ?in_batches_of: Integer, ?include_discarded: bool,
  #|  ?discarded_older_than: (Numeric | ActiveSupport::Duration | false)?) -> Integer
  def self.cleanup_preserved_jobs(older_than: nil, in_batches_of: 1_000, include_discarded: GoodJob.configuration.cleanup_discarded_jobs?, discarded_older_than: nil)
    older_than = GoodJob.configuration.cleanup_succeeded_jobs_after if older_than.nil?
    discarded_older_than = GoodJob.configuration.cleanup_discarded_jobs_before_seconds_ago if discarded_older_than.nil?

    now = Time.current
    timestamp = older_than ? now - older_than : nil
    discarded_timestamp = if !include_discarded || discarded_older_than == false
                            nil
                          elsif discarded_older_than
                            now - discarded_older_than
                          else
                            timestamp
                          end

    instrument_payload = { older_than: older_than, timestamp: timestamp }
    if include_discarded && discarded_older_than
      instrument_payload[:discarded_older_than] = discarded_older_than
      instrument_payload[:discarded_timestamp] = discarded_timestamp
    end

    ActiveSupport::Notifications.instrument("cleanup_preserved_jobs.good_job", instrument_payload) do |payload|
      deleted_jobs_count = 0
      deleted_batches_count = 0
      deleted_executions_count = 0

      jobs_queries = cleanup_queries(GoodJob::Job, timestamp, discarded_timestamp)
      jobs_queries.each do |jobs_query|
        jobs_query = jobs_query.order(finished_at: :asc).limit(in_batches_of)
        loop do
          break if GoodJob.current_thread_shutting_down?

          active_job_ids = jobs_query.pluck(:active_job_id)
          break if active_job_ids.empty?

          deleted_executions = GoodJob::Execution.where(active_job_id: active_job_ids).delete_all
          deleted_executions_count += deleted_executions

          deleted_jobs = GoodJob::Job.where(active_job_id: active_job_ids).delete_all
          deleted_jobs_count += deleted_jobs
        end
      end

      GoodJob::ConcurrencyClaim.cleanup_orphaned if GoodJob::ConcurrencyClaim.table_exists?

      batches_queries = cleanup_queries(GoodJob::BatchRecord, timestamp, discarded_timestamp)
      batches_queries.each do |batches_query|
        batches_query = batches_query.limit(in_batches_of)
        loop do
          break if GoodJob.current_thread_shutting_down?

          deleted = batches_query.delete_all
          break if deleted.zero?

          deleted_batches_count += deleted
        end
      end

      payload[:destroyed_batches_count] = deleted_batches_count
      payload[:destroyed_executions_count] = deleted_executions_count
      payload[:destroyed_jobs_count] = deleted_jobs_count

      destroyed_records_count = deleted_batches_count + deleted_executions_count + deleted_jobs_count
      payload[:destroyed_records_count] = destroyed_records_count

      destroyed_records_count
    end
  end

  # The queries for the finished records of +model+ that {.cleanup_preserved_jobs} destroys:
  # succeeded records finished before +timestamp+ and discarded records finished before
  # +discarded_timestamp+. A +nil+ timestamp keeps those records.
  # @param model The model to query.
  # @param timestamp Destroy succeeded records finished before this time.
  # @param discarded_timestamp Destroy discarded records finished before this time.
  #: (singleton(GoodJob::Job) | singleton(GoodJob::BatchRecord) model, ActiveSupport::TimeWithZone? timestamp,
  #|  ActiveSupport::TimeWithZone? discarded_timestamp) -> Array[ActiveRecord::Relation]
  def self.cleanup_queries(model, timestamp, discarded_timestamp)
    return [model.finished_before(timestamp)] if timestamp && timestamp == discarded_timestamp

    [
      (model.finished_before(timestamp).succeeded if timestamp),
      (model.finished_before(discarded_timestamp).discarded if discarded_timestamp),
    ].compact
  end
  private_class_method :cleanup_queries

  # Perform all queued jobs in the current thread.
  # This is primarily intended for usage in a test environment.
  # Unhandled job errors will be raised.
  # @param queue_string Queues to execute jobs from
  # @param limit Maximum number of iterations for the loop
  #: (?String queue_string, ?limit: Integer?) -> void
  def self.perform_inline(queue_string = "*", limit: nil)
    job_performer = JobPerformer.new(queue_string)
    iteration = 0
    loop do
      break if limit && iteration >= limit

      result = Rails.application.executor.wrap { job_performer.next }
      break unless result
      raise result.unhandled_error if result.unhandled_error

      iteration += 1
    end
  end

  # Tests whether GoodJob can be safely upgraded to v4
  #: () -> bool
  def self.v4_ready?
    GoodJob.deprecator.warn(<<~MSG)
      Calling `GoodJob.v4_ready?` is deprecated and will be removed in GoodJob v5.
      If you are reading this deprecation you are already on v4.
    MSG
    true
  end

  # Deprecator for providing deprecation warnings.
  #: () -> ActiveSupport::Deprecation
  def self.deprecator
    @_deprecator ||= begin
      next_major_version = GEM_VERSION.segments.first.to_i + 1
      ActiveSupport::Deprecation.new("#{next_major_version}.0", "GoodJob")
    end
  end

  # Whether all GoodJob migrations have been applied.
  # For use in tests/CI to validate GoodJob is up-to-date.
  #: () -> bool
  def self.migrated?
    GoodJob::Execution.connection_pool.with_connection do |connection|
      connection.index_name_exists?(GoodJob::Execution.table_name, :index_good_job_executions_on_created_at)
    end
  end

  # Pause job execution for a given queue or job class.
  # @param queue Queue name to pause
  # @param job_class Job class name to pause
  #: (?queue: String?, ?job_class: String?) -> void
  def self.pause(queue: nil, job_class: nil)
    GoodJob::Setting.pause(queue: queue, job_class: job_class)
  end

  # Unpause job execution for a given queue or job class.
  # @param queue Queue name to unpause
  # @param job_class Job class name to unpause
  # @param label Label to unpause
  #: (?queue: String?, ?job_class: String?, ?label: String?) -> void
  def self.unpause(queue: nil, job_class: nil, label: nil)
    GoodJob::Setting.unpause(queue: queue, job_class: job_class, label: label)
  end

  # Check if job execution is paused for a given queue or job class.
  # @param active_job Job to check by its queue, class, and labels
  # @param queue Queue name to check
  # @param job_class Job class name to check
  # @param label Label to check
  #: (?active_job: ActiveJob::Base?, ?queue: String?, ?job_class: String?, ?label: String?) -> (Symbol | bool)
  def self.paused?(active_job: nil, queue: nil, job_class: nil, label: nil)
    GoodJob::Setting.paused?(active_job: active_job, queue: queue, job_class: job_class, label: label)
  end

  # Get a list of all paused queues and job classes
  # @param type Return only this type of paused item: +:queues+, +:job_classes+, or +:labels+
  # @return Hash with :queues, :job_classes, :labels arrays of paused items, or one array when +type+ is given
  #: (?Symbol? type) -> (Hash[Symbol, Array[String]] | Array[String])
  def self.paused(type = nil)
    GoodJob::Setting.paused(type)
  end

  # Whether this process was initialized via the GoodJob executable (`$ good_job`)
  #: () -> bool
  def self.cli?
    GoodJob::CLI.within_exe?
  end
end

ActiveSupport.run_load_hooks(:good_job, GoodJob)
