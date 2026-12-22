# typed: true
# frozen_string_literal: true

require "active_support/core_ext/numeric/time"

require_relative "configuration/validator"

module GoodJob
  #
  # +GoodJob::Configuration+ provides normalized configuration information to
  # the rest of GoodJob. It combines environment information with explicitly
  # set options to get the final values for each option.
  #
  class Configuration
    # Valid execution modes.
    EXECUTION_MODES = [:async, :async_all, :async_server, :external, :inline].freeze
    # Default number of threads to use per {Scheduler}
    DEFAULT_THREADS = 5
    # @deprecated Use {DEFAULT_THREADS} instead.
    DEFAULT_MAX_THREADS = DEFAULT_THREADS
    deprecate_constant :DEFAULT_MAX_THREADS
    # Default number of seconds between polls for jobs
    DEFAULT_POLL_INTERVAL = 10
    # Default poll interval for async in development environment
    DEFAULT_DEVELOPMENT_ASYNC_POLL_INTERVAL = -1
    # Default number of threads to use per {Scheduler}
    DEFAULT_MAX_CACHE = 10_000
    # Default number of seconds to preserve jobs for {CLI#cleanup_preserved_jobs} and {GoodJob.cleanup_preserved_jobs}
    DEFAULT_CLEANUP_PRESERVED_JOBS_BEFORE_SECONDS_AGO = 14.days.to_i
    # Default number of jobs to execute between preserved job cleanup runs
    DEFAULT_CLEANUP_INTERVAL_JOBS = 1_000
    # Default number of seconds to wait between preserved job cleanup runs
    DEFAULT_CLEANUP_INTERVAL_SECONDS = 10.minutes.to_i
    # Default to always wait for jobs to finish for {Adapter#shutdown}
    DEFAULT_SHUTDOWN_TIMEOUT = -1
    # Default to not running cron
    DEFAULT_ENABLE_CRON = false
    # Default to enabling LISTEN/NOTIFY
    DEFAULT_ENABLE_LISTEN_NOTIFY = true
    # Default Dashboard I18n locale
    DEFAULT_DASHBOARD_DEFAULT_LOCALE = :en
    # Default Dashboard Live Poll button enabled
    DEFAULT_DASHBOARD_LIVE_POLL_ENABLED = true
    # Default enqueue_after_transaction_commit
    DEFAULT_ENQUEUE_AFTER_TRANSACTION_COMMIT = false
    # Default enable_pauses setting
    DEFAULT_ENABLE_PAUSES = false
    # Default number of candidate jobs to query when polling
    DEFAULT_QUEUE_SELECT_LIMIT = 1_000
    # Valid dequeue query sorts
    DEQUEUE_QUERY_SORTS = [:created_at, :scheduled_at].freeze
    # Valid lock strategies
    LOCK_STRATEGIES = [:advisory, :skiplocked, :hybrid].freeze

    def self.validate_execution_mode(execution_mode)
      raise ArgumentError, "GoodJob execution mode must be one of #{EXECUTION_MODES.join(', ')}. It was '#{execution_mode}' which is not valid." unless execution_mode.in?(EXECUTION_MODES)
    end

    def self.validate_dequeue_query_sort(dequeue_query_sort)
      raise ArgumentError, "GoodJob dequeue query sortmust be one of #{DEQUEUE_QUERY_SORTS.join(', ')}. It was '#{dequeue_query_sort}' which is not valid." unless dequeue_query_sort.in?(DEQUEUE_QUERY_SORTS)
    end

    # The options that were explicitly set when initializing +Configuration+.
    # It is safe to modify this hash in place; be sure to symbolize keys.
    # @return [Hash]
    attr_reader :options

    # The environment from which to read GoodJob's environment variables. By
    # default, this is the current process's environment, but it can be set
    # to something else in {#initialize}.
    # @return [Hash]
    attr_reader :env

    # Returns the maximum number of threads GoodJob might consume
    # @param warn [Boolean] whether to print a warning when over the limit
    # @return [Integer]
    def self.total_estimated_threads(warn: false)
      utility_threads = GoodJob::SharedExecutor::MAX_THREADS
      scheduler_threads = GoodJob::Scheduler.instances.sum { |scheduler| scheduler.stats[:max_threads] }

      good_job_threads = utility_threads + scheduler_threads
      puma_threads = (Puma::Server.current&.max_threads if defined?(Puma::Server)) || 0

      total_threads = good_job_threads + puma_threads
      activerecord_pool_size = ActiveRecord::Base.connection_pool&.size

      if warn && activerecord_pool_size && total_threads > activerecord_pool_size
        message = "GoodJob is using #{good_job_threads} threads, " \
                  "#{" and Puma is using #{puma_threads} threads, " if puma_threads.positive?}" \
                  "which is #{total_threads - activerecord_pool_size} thread(s) more than ActiveRecord's database connection pool size of #{activerecord_pool_size}. " \
                  "Consider increasing ActiveRecord's database connection pool size in config/database.yml."

        GoodJob.logger.warn message
      end

      good_job_threads
    end

    # @param options [Hash] Any explicitly specified configuration options to
    #   use. Keys are symbols that match the various methods on this class.
    # @param env [Hash] A +Hash+ from which to read environment variables that
    #   might specify additional configuration values.
    def initialize(options, env: ENV)
      @options = options
      @env = env

      @_in_webserver = nil
    end

    def validate!
      self.class.validate_execution_mode(execution_mode)
      self.class.validate_dequeue_query_sort(dequeue_query_sort)
    end

    # +valid?+ checks whether the configuration is valid, e.g. whether Cron
    # entries reference Job classes that exist. Intended to be used in a
    # test, for example: +expect(GoodJob.configuration).to be_valid+
    # +errors+ contains any errors from the most recent call to +valid?+.
    delegate :valid?, :errors, to: :validator

    # Specifies how and where jobs should be executed. See {Adapter#initialize}
    # for more details on possible values.
    # @return [Symbol]
    def execution_mode
      mode = options[:execution_mode] ||
             rails_config[:execution_mode] ||
             env['GOOD_JOB_EXECUTION_MODE']
      mode = mode.to_sym if mode

      if mode
        if GoodJob::CLI.within_exe? && [:async, :async_server].include?(mode)
          :external
        else
          mode
        end
      elsif GoodJob::CLI.within_exe?
        :external
      elsif Rails.env.development?
        :async
      elsif Rails.env.test?
        :inline
      else # rubocop:disable Lint/DuplicateBranch
        :external
      end
    end

    # Indicates the default number of threads to use per {Scheduler}. Note that
    # {#queue_string} may provide more specific thread counts to use with
    # individual schedulers.
    # @return [Integer]
    def threads
      (
        options[:threads] ||
          rails_config[:threads] ||
          env['GOOD_JOB_THREADS'] ||
          deprecated_value(
            replacement: "the `threads:` option, `config.good_job.threads`, or the `GOOD_JOB_THREADS` environment variable",
            options_key: :max_threads,
            rails_config_key: :max_threads,
            env_var: 'GOOD_JOB_MAX_THREADS'
          ) ||
          env['RAILS_MAX_THREADS'] ||
          DEFAULT_THREADS
      ).to_i
    end

    # @deprecated Use {#threads} instead.
    # @return [Integer]
    def max_threads
      threads
    end

    # The number of subprocesses to fork when running in cluster mode. When
    # this is +0+ (the default), GoodJob runs entirely in the current process
    # (the historical behavior). When it is +1+ or greater, the +good_job+
    # command boots a {GoodJob::Supervisor} that forks and supervises this many
    # {GoodJob::Subprocess}es, each running its own {GoodJob::Capsule}. Forking
    # allows the operating system to share memory pages copy-on-write.
    #
    # When {#queue_string} contains pipe-delimited pools (e.g.
    # +"elephant:2|mice:2"+), the count is instead derived from the number of
    # pools (one subprocess per pool) and any configured count is ignored.
    # @return [Integer]
    def subprocesses
      pools = queue_pools
      return pools.size if pools.size > 1

      configured_subprocesses
    end

    # Whether GoodJob should run in cluster mode, forking and supervising
    # subprocesses. Requires a positive {#subprocesses} count and a platform
    # that supports +Process.fork+ (i.e. not JRuby or Windows).
    # @return [Boolean]
    def cluster?
      # +::Process+ must be fully qualified: inside the +GoodJob+ namespace a
      # bare +Process+ resolves to the +GoodJob::Process+ ActiveRecord model.
      subprocesses >= 1 && ::Process.respond_to?(:fork)
    end

    # One {GoodJob::Configuration} per subprocess the supervisor should fork.
    # A pipe (+|+) in the queue configuration is a subprocess boundary: each
    # pipe-delimited pool becomes its own subprocess whose {#queue_string} is
    # that pool (still parsed with the usual +;+/+:+/+,+ syntax), and the count
    # comes from the number of pools. Without a pipe, {#subprocesses} identical
    # configurations are returned. The +|+ is never passed to the queue parser.
    # @return [Array<GoodJob::Configuration>]
    def subprocess_configs
      pools = queue_pools
      if pools.size > 1
        if configured_subprocesses.positive?
          GoodJob.logger.warn(
            "GOOD_JOB_SUBPROCESSES (#{configured_subprocesses}) is ignored because GOOD_JOB_QUEUES defines #{pools.size} pipe-delimited subprocess pools."
          )
        end
        pools.map { |pool| subprocess_config(pool) }
      else
        Array.new(subprocesses) { subprocess_config(queue_string) }
      end
    end

    # The queue configuration with each pipe-delimited subprocess pool rewritten as
    # a +;+-delimited scheduler group, so that a single process can serve every pool.
    # A +|+ means nothing to the queue parser, so {MultiScheduler} builds its
    # schedulers from this rather than from {#queue_string}.
    # @return [String]
    def flattened_queue_string
      queue_pools.join(';')
    end

    # Describes which queues to execute jobs from and how those queues should
    # be grouped into {Scheduler} instances. See
    # {file:README.md#optimize-queues-threads-and-processes} for more details
    # on the format of this string.
    # @return [String]
    def queue_string
      options[:queues].presence ||
        rails_config[:queues].presence ||
        env['GOOD_JOB_QUEUES'].presence ||
        '*'
    end

    # The number of seconds between polls for jobs. GoodJob will execute jobs
    # on queues continuously until a queue is empty, at which point it will
    # poll (using this interval) for new queued jobs to execute.
    # @return [Integer]
    def poll_interval
      interval =
        options[:poll_interval] ||
        rails_config[:poll_interval] ||
        env['GOOD_JOB_POLL_INTERVAL']

      if interval
        interval.to_i
      elsif Rails.env.development? && execution_mode.in?([:async, :async_all, :async_server])
        DEFAULT_DEVELOPMENT_ASYNC_POLL_INTERVAL
      else
        DEFAULT_POLL_INTERVAL
      end
    end

    # The maximum number of future-scheduled jobs to store in memory.
    # Storing future-scheduled jobs in memory reduces execution latency
    # at the cost of increased memory usage. 10,000 stored jobs = ~20MB.
    # @return [Integer]
    def max_cache
      (
        options[:max_cache] ||
          rails_config[:max_cache] ||
          env['GOOD_JOB_MAX_CACHE'] ||
          DEFAULT_MAX_CACHE
      ).to_i
    end

    # The number of seconds to wait for jobs to finish when shutting down
    # before stopping the thread. +-1+ is forever.
    # @return [Float]
    def shutdown_timeout
      (
        options[:shutdown_timeout] ||
          rails_config[:shutdown_timeout] ||
          env['GOOD_JOB_SHUTDOWN_TIMEOUT'] ||
          DEFAULT_SHUTDOWN_TIMEOUT
      ).to_f
    end

    # Whether to run cron
    # @return [Boolean]
    def enable_cron
      value = ActiveModel::Type::Boolean.new.cast(
        options[:enable_cron] ||
          rails_config[:enable_cron] ||
          env['GOOD_JOB_ENABLE_CRON'] ||
          false
      )
      value && cron.size.positive?
    end

    alias enable_cron? enable_cron

    def cron
      env_cron = JSON.parse(ENV.fetch('GOOD_JOB_CRON'), symbolize_names: true) if ENV['GOOD_JOB_CRON'].present?
      rails_config_cron = rails_config[:cron].presence

      options[:cron] ||
        rails_config_cron ||
        env_cron ||
        {}
    end

    def cron_entries
      cron.map { |cron_key, params| GoodJob::CronEntry.new(params.merge(key: cron_key)) }
    end

    # When the cron manager starts, enqueue cron jobs that were scheduled within this period of time.
    # @return [ActiveSupport::Duration, nil]
    def cron_graceful_restart_period
      value = (
        options[:cron_graceful_restart_period] ||
          rails_config[:cron_graceful_restart_period] ||
          env['GOOD_JOB_CRON_GRACEFUL_RESTART_PERIOD']
      ).to_i
      value.positive? ? value.seconds : nil
    end

    # The number of queued jobs to select when polling for a job to run.
    # This limit is intended to avoid locking a large number of rows when selecting eligible jobs
    # from the queue. This value should be higher than the total number of threads across all good_job
    # processes to ensure a thread can retrieve an eligible and unlocked job.
    # @return [Integer]
    def queue_select_limit
      (
        options[:queue_select_limit] ||
          rails_config[:queue_select_limit] ||
          env['GOOD_JOB_QUEUE_SELECT_LIMIT'] ||
          DEFAULT_QUEUE_SELECT_LIMIT
      ).to_i
    end

    # The number of seconds that a good_job process will idle with out running a job before exiting
    # @return [Integer, nil] Number of seconds or nil means do not idle out.
    def idle_timeout
      (
        options[:idle_timeout] ||
          rails_config[:idle_timeout] ||
          env['GOOD_JOB_IDLE_TIMEOUT']
      )&.to_i || nil
    end

    # Number of seconds after finishing that a succeeded job record is kept before
    # {GoodJob.cleanup_preserved_jobs} destroys it. +false+ keeps succeeded jobs forever.
    #
    # Set with +config.good_job.cleanup_succeeded_jobs_after+ (+nil+ or +false+ keeps forever),
    # +GOOD_JOB_CLEANUP_SUCCEEDED_JOBS_AFTER+ (+false+ keeps forever), or the CLI's +--cleanup-succeeded-jobs-after+.
    # When unset, falls back to the deprecated +cleanup_preserved_jobs_before_seconds_ago+ settings, then 14 days.
    # @return [Integer, false]
    def cleanup_succeeded_jobs_after
      configured = configured_succeeded_retention
      return configured unless configured.nil?

      (
        options[:before_seconds_ago] ||
          rails_config[:cleanup_preserved_jobs_before_seconds_ago] ||
          env['GOOD_JOB_CLEANUP_PRESERVED_JOBS_BEFORE_SECONDS_AGO'].presence ||
          DEFAULT_CLEANUP_PRESERVED_JOBS_BEFORE_SECONDS_AGO
      ).to_i
    end

    # Number of seconds after finishing that a discarded job record is kept before
    # {GoodJob.cleanup_preserved_jobs} destroys it. +false+ keeps discarded jobs forever.
    #
    # Set with +config.good_job.cleanup_discarded_jobs_after+ (+nil+ or +false+ keeps forever),
    # +GOOD_JOB_CLEANUP_DISCARDED_JOBS_AFTER+ (+false+ keeps forever), or the CLI's +--cleanup-discarded-jobs-after+.
    # When unset, falls back to the deprecated +cleanup_discarded_jobs+ and
    # +cleanup_discarded_jobs_before_seconds_ago+ settings, then to {#cleanup_succeeded_jobs_after}.
    # @return [Integer, false]
    def cleanup_discarded_jobs_after
      return false unless cleanup_discarded_jobs?

      cleanup_discarded_jobs_before_seconds_ago || cleanup_succeeded_jobs_after
    end

    # Whether discarded jobs may be destroyed. +false+ only when discarded jobs
    # are themselves configured to be kept forever.
    # @deprecated Use {#cleanup_discarded_jobs_after}; +false+ means discarded jobs are kept forever.
    # @return [Boolean]
    def cleanup_discarded_jobs?
      configured = configured_discarded_retention
      return configured != false unless configured.nil?
      return rails_config[:cleanup_discarded_jobs] unless rails_config[:cleanup_discarded_jobs].nil?

      # Unlike the other cleanup variables, a blank value is not treated as unset: an empty string has always
      # kept discarded jobs forever, and treating it as unset would start destroying them.
      return ActiveModel::Type::Boolean.new.cast(env['GOOD_JOB_CLEANUP_DISCARDED_JOBS']) unless env['GOOD_JOB_CLEANUP_DISCARDED_JOBS'].nil?

      true
    end

    # Number of seconds to preserve succeeded jobs before automatic destruction.
    # @deprecated Use {#cleanup_succeeded_jobs_after}.
    # @return [Integer, false]
    def cleanup_preserved_jobs_before_seconds_ago
      cleanup_succeeded_jobs_after
    end

    # Number of seconds to preserve discarded jobs before automatic destruction,
    # or +nil+ when no duration is configured separately from succeeded jobs.
    # @deprecated Use {#cleanup_discarded_jobs_after}.
    # @return [Integer, nil]
    def cleanup_discarded_jobs_before_seconds_ago
      configured = configured_discarded_retention
      return configured || nil unless configured.nil?

      (
        options[:discarded_before_seconds_ago] ||
          rails_config[:cleanup_discarded_jobs_before_seconds_ago] ||
          env['GOOD_JOB_CLEANUP_DISCARDED_JOBS_BEFORE_SECONDS_AGO'].presence
      )&.to_i
    end

    # Number of jobs a {Scheduler} will execute before automatically cleaning up preserved jobs.
    # Positive values will clean up after that many jobs have run, false or 0 will disable, and -1 will clean up after every job.
    # @return [Integer, Boolean, nil]
    def cleanup_interval_jobs
      value = if rails_config.key?(:cleanup_interval_jobs)
                rails_config[:cleanup_interval_jobs]
              elsif env.key?('GOOD_JOB_CLEANUP_INTERVAL_JOBS')
                env['GOOD_JOB_CLEANUP_INTERVAL_JOBS']
              end

      if value.in? [nil, "", true]
        DEFAULT_CLEANUP_INTERVAL_JOBS
      elsif value.in? [0, "0", false, "false"]
        false
      else
        value ? value.to_i : false
      end
    end

    # Number of seconds a {Scheduler} will wait before automatically cleaning up preserved jobs.
    # Positive values will clean up after that many jobs have run, false or 0 will disable, and -1 will clean up after every job.
    # @return [Integer, Boolean, nil]
    def cleanup_interval_seconds
      value = if rails_config.key?(:cleanup_interval_seconds)
                rails_config[:cleanup_interval_seconds]
              elsif env.key?('GOOD_JOB_CLEANUP_INTERVAL_SECONDS')
                env['GOOD_JOB_CLEANUP_INTERVAL_SECONDS']
              end

      if value.nil? || value == "" || value == true
        DEFAULT_CLEANUP_INTERVAL_SECONDS
      elsif value.in? [0, "0", false, "false"]
        false
      else
        value ? value.to_i : false
      end
    end

    # Tests whether to daemonize the process.
    # @return [Boolean]
    def daemonize?
      options[:daemonize] || false
    end

    # Path of the pidfile to create when running as a daemon.
    # @return [Pathname,String]
    def pidfile
      options[:pidfile] ||
        env['GOOD_JOB_PIDFILE'] ||
        Rails.application.root.join('tmp', 'pids', 'good_job.pid')
    end

    # Port of the probe server
    # @return [nil, Integer]
    def probe_port
      (options[:probe_port] ||
        env['GOOD_JOB_PROBE_PORT']
      )&.to_i
    end

    # Probe server handler
    # @return [nil, Symbol]
    def probe_handler
      (options[:probe_handler] ||
        rails_config[:probe_handler] ||
        env['GOOD_JOB_PROBE_HANDLER']
      )&.to_sym
    end

    # Rack compliant application to be run on the ProbeServer
    # @return [nil, Class]
    def probe_app
      rails_config[:probe_app]
    end

    def enable_listen_notify
      return options[:enable_listen_notify] unless options[:enable_listen_notify].nil?
      return rails_config[:enable_listen_notify] unless rails_config[:enable_listen_notify].nil?
      return ActiveModel::Type::Boolean.new.cast(env['GOOD_JOB_ENABLE_LISTEN_NOTIFY']) unless env['GOOD_JOB_ENABLE_LISTEN_NOTIFY'].nil?

      DEFAULT_ENABLE_LISTEN_NOTIFY
    end

    def dashboard_default_locale
      rails_config[:dashboard_default_locale] || DEFAULT_DASHBOARD_DEFAULT_LOCALE
    end

    def dashboard_live_poll_enabled
      return rails_config[:dashboard_live_poll_enabled] unless rails_config[:dashboard_live_poll_enabled].nil?

      DEFAULT_DASHBOARD_LIVE_POLL_ENABLED
    end

    # Whether the Adapter should have Active Job enqueue jobs after the transaction has committed.
    # @return [Boolean]
    def enqueue_after_transaction_commit
      return options[:enqueue_after_transaction_commit] unless options[:enqueue_after_transaction_commit].nil?
      return rails_config[:enqueue_after_transaction_commit] unless rails_config[:enqueue_after_transaction_commit].nil?

      DEFAULT_ENQUEUE_AFTER_TRANSACTION_COMMIT
    end

    # Whether the job processing can be paused.
    # @return [Boolean]
    def enable_pauses
      return options[:enable_pauses] unless options[:enable_pauses].nil?
      return rails_config[:enable_pauses] unless rails_config[:enable_pauses].nil?
      return ActiveModel::Type::Boolean.new.cast(env['GOOD_JOB_ENABLE_PAUSES']) unless env['GOOD_JOB_ENABLE_PAUSES'].nil?

      DEFAULT_ENABLE_PAUSES
    end

    # Strategy for locking jobs during dequeue.
    # @return [Symbol]
    def lock_strategy
      (
        options[:lock_strategy] ||
          rails_config[:lock_strategy] ||
          env['GOOD_JOB_LOCK_STRATEGY'] ||
          :advisory
      )&.to_sym
    end

    # Whether running in a web server process.
    # @return [Boolean, nil]
    def in_webserver?
      return @_in_webserver unless @_in_webserver.nil?

      @_in_webserver = Rails.const_defined?(:Server) || begin
        self_caller = caller
        self_caller.grep(%r{config.ru}).any? || # EXAMPLE: config.ru:3:in `block in <main>' OR config.ru:3:in `new_from_string'
          self_caller.grep(%r{puma/request}).any? || # EXAMPLE: puma-5.6.4/lib/puma/request.rb:76:in `handle_request'
          self_caller.grep(%r{puma/response}).any? || # EXAMPLE: puma-8.0.2/lib/puma/response.rb:78:in 'Puma::Response#handle_request'
          self_caller.grep(%r{/puma/(?:cluster/worker|single)\.rb:\d+:}).any? || # EXAMPLE: puma-7.2.0/lib/puma/cluster/worker.rb:58:in `run' or puma-7.2.0/lib/puma/single.rb:44:in `run'
          self_caller.grep(%{/rack/handler/}).any? || # EXAMPLE: iodine-0.7.44/lib/rack/handler/iodine.rb:13:in `start'
          (Concurrent.on_jruby? && self_caller.grep(%r{jruby/rack/rails_booter}).any?) # EXAMPLE: uri:classloader:/jruby/rack/rails_booter.rb:83:in `load_environment'
      end || false
    end

    def lower_thread_priority
      return options[:lower_thread_priority] unless options[:lower_thread_priority].nil?
      return rails_config[:lower_thread_priority] unless rails_config[:lower_thread_priority].nil?
      return ActiveModel::Type::Boolean.new.cast(env['GOOD_JOB_LOWER_THREAD_PRIORITY']) unless env['GOOD_JOB_LOWER_THREAD_PRIORITY'].nil?

      nil
    end

    # Whether to take an advisory lock on the process record in the notifier reactor.
    # @return [Boolean]
    def advisory_lock_heartbeat
      return options[:advisory_lock_heartbeat] unless options[:advisory_lock_heartbeat].nil?
      return rails_config[:advisory_lock_heartbeat] unless rails_config[:advisory_lock_heartbeat].nil?
      return ActiveModel::Type::Boolean.new.cast(env['GOOD_JOB_ADVISORY_LOCK_HEARTBEAT']) unless env['GOOD_JOB_ADVISORY_LOCK_HEARTBEAT'].nil?

      Rails.env.development?
    end

    # TODO: Remove :created_at and this option entirely in the next major version; :scheduled_at will become the only behavior.
    def dequeue_query_sort
      (options[:dequeue_query_sort] || rails_config[:dequeue_query_sort] || :created_at).to_sym
    end

    # Emits a deprecation warning when +dequeue_query_sort+ has not been
    # explicitly configured, because the default will change from +:created_at+
    # to +:scheduled_at+ (and the option will be removed) in the next major version.
    # @return [void]
    def warn_dequeue_query_sort_default
      return unless options[:dequeue_query_sort].nil? && rails_config[:dequeue_query_sort].nil?

      GoodJob.deprecator.warn(<<~MSG.squish)
        GoodJob will dequeue jobs ordered by `scheduled_at` instead of `created_at` in the next major version,
        and the `dequeue_query_sort` option will be removed. Opt in to the new behavior now and silence this
        warning by setting `config.good_job.dequeue_query_sort = :scheduled_at`.
      MSG
    end

    # Emits a deprecation warning for each cleanup setting that has been replaced by
    # +cleanup_succeeded_jobs_after+ or +cleanup_discarded_jobs_after+ and is still
    # set in the Rails config or environment.
    # @return [void]
    def warn_deprecated_cleanup_options
      {
        cleanup_preserved_jobs_before_seconds_ago: "`cleanup_succeeded_jobs_after`",
        cleanup_discarded_jobs_before_seconds_ago: "`cleanup_discarded_jobs_after`",
        cleanup_discarded_jobs: "`cleanup_discarded_jobs_after` (`false` keeps discarded jobs forever)",
      }.each do |name, replacement|
        env_var = "GOOD_JOB_#{name.to_s.upcase}"
        sources = []
        sources << "`config.good_job.#{name}`" unless rails_config[name].nil?
        # A blank value is unset, except for +cleanup_discarded_jobs+; see {#cleanup_discarded_jobs?}
        env_set = name == :cleanup_discarded_jobs ? !env[env_var].nil? : env[env_var].present?
        sources << "the `#{env_var}` environment variable" if env_set

        sources.each do |source|
          GoodJob.deprecator.warn(<<~MSG.squish)
            Configuring GoodJob with #{source} is deprecated and will be removed in the next major version.
            Use #{replacement} instead.
          MSG
        end
      end
    end

    # Resolves lazily memoized values so the configuration can be frozen.
    # @return [self]
    def prepare_for_sharing
      in_webserver?
      validator
      @_rails_config = rails_config
      self
    end

    private

    # @return [Integer, false, nil] see {#configured_retention}
    def configured_succeeded_retention
      configured_retention(
        options_key: :cleanup_succeeded_jobs_after,
        deprecated_options_key: :before_seconds_ago,
        rails_config_key: :cleanup_succeeded_jobs_after,
        env_var: 'GOOD_JOB_CLEANUP_SUCCEEDED_JOBS_AFTER'
      )
    end

    # @return [Integer, false, nil] see {#configured_retention}
    def configured_discarded_retention
      configured_retention(
        options_key: :cleanup_discarded_jobs_after,
        deprecated_options_key: :discarded_before_seconds_ago,
        rails_config_key: :cleanup_discarded_jobs_after,
        env_var: 'GOOD_JOB_CLEANUP_DISCARDED_JOBS_AFTER'
      )
    end

    # Reads a retention period from the current (not deprecated) settings: options,
    # then Rails config, then environment variable. A deprecated option given
    # explicitly, such as a CLI flag, still overrides the Rails config and environment.
    # @return [Integer, false, nil] seconds, +false+ to keep forever, or +nil+ when none are set
    def configured_retention(options_key:, deprecated_options_key:, rails_config_key:, env_var:)
      return cast_retention(options[options_key]) unless options[options_key].nil?
      return unless rails_config.key?(rails_config_key) || env[env_var].present?
      return options[deprecated_options_key].to_i if options[deprecated_options_key]

      cast_retention(rails_config.key?(rails_config_key) ? rails_config[rails_config_key] : env[env_var])
    end

    # @return [Integer, false]
    # @raise [ArgumentError] when a string is not a number, because +to_i+ would turn it
    #   into +0+ and destroy every finished job.
    def cast_retention(value)
      return false if value.nil? || value == false
      return value.to_i unless value.is_a?(String)
      return false if value.strip.downcase.in?(%w[false never])

      Float(value).to_i
    end

    # Reads a configuration value from one or more deprecated sources, emitting a
    # deprecation warning (naming the +replacement+) when a value is found. This
    # keeps "submerged" configuration—explicit options, Rails config, and
    # environment variables—discoverable as they are renamed across releases.
    #
    # Deprecated sources are checked in the same precedence order as live
    # configuration: options, then Rails config, then environment variable.
    #
    # @param replacement [String] human-readable description of what to use instead
    # @param options_key [Symbol, nil] deprecated key in {#options}
    # @param rails_config_key [Symbol, nil] deprecated key in +config.good_job+
    # @param env_var [String, nil] deprecated environment variable name
    # @return the found value, or +nil+ if none of the deprecated sources are set
    def deprecated_value(replacement:, options_key: nil, rails_config_key: nil, env_var: nil)
      source, value = if options_key && !options[options_key].nil?
                        ["the `#{options_key}:` option", options[options_key]]
                      elsif rails_config_key && !rails_config[rails_config_key].nil?
                        ["`config.good_job.#{rails_config_key}`", rails_config[rails_config_key]]
                      elsif env_var && !env[env_var].nil?
                        ["the `#{env_var}` environment variable", env[env_var]]
                      end
      return if value.nil?

      GoodJob.deprecator.warn("Configuring GoodJob with #{source} is deprecated. Use #{replacement} instead.")
      value
    end

    # The pipe-delimited subprocess pools within the queue configuration, if any.
    # @return [Array<String>]
    def queue_pools
      queue_string.split('|').map(&:strip).reject(&:empty?)
    end

    # The explicitly configured subprocess count (before pipe-pool derivation).
    # @return [Integer]
    def configured_subprocesses
      (
        options[:subprocesses] ||
          rails_config[:subprocesses] ||
          env['GOOD_JOB_SUBPROCESSES'] ||
          0
      ).to_i
    end

    # Builds a per-subprocess configuration that runs the given queue pool.
    # @param queues [String]
    # @return [GoodJob::Configuration]
    def subprocess_config(queues)
      self.class.new(options.merge(queues: queues), env: env)
    end

    def validator
      @_validator ||= Validator.new(self)
    end

    def rails_config
      @_rails_config || Rails.application.config.good_job
    end
  end
end
