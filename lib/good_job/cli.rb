# typed: true
# frozen_string_literal: true

require 'thor'

module GoodJob
  #
  # Implements the +good_job+ command-line tool, which executes jobs and
  # provides other utilities. The actual entry point is in +exe/good_job+, but
  # it just sets up and calls this class.
  #
  # The +good_job+ command-line tool is based on Thor, a CLI framework for
  # Ruby. For more on general usage, see http://whatisthor.com/ and
  # https://github.com/erikhuda/thor/wiki.
  #
  class CLI < Thor
    # Path to the local Rails application's environment configuration.
    # Requiring this loads the application's configuration and classes.
    RAILS_ENVIRONMENT_RB = File.expand_path("config/environment.rb")

    # Number of seconds between checking shutdown conditions
    SHUTDOWN_EVENT_TIMEOUT = 10

    # Number of seconds between checking shutdown conditions when idle-timeout is enabled
    SHUTDOWN_EVENT_TIMEOUT_FOR_IDLE_TIMEOUT = 1

    class << self
      # Whether the CLI is running from the executable
      # @return [Boolean, nil]
      attr_accessor :within_exe
      alias within_exe? within_exe

      # Whether the CLI's default logger should log to STDOUT.
      # @return [Boolean, nil]
      attr_accessor :log_to_stdout

      # Whether the CLI's default logger logs to STDOUT.
      # @return Whether to log to STDOUT.
      #: -> bool?
      def log_to_stdout?
        GoodJob::CLI.log_to_stdout.nil? ? GoodJob::CLI.within_exe? : GoodJob::CLI.log_to_stdout
      end

      # Tell Thor to exit with a failure status when a command fails.
      # @!visibility private
      #: -> bool
      def exit_on_failure?
        true
      end
    end

    # @!macro thor.desc
    #   @!method $1
    #   @return [void]
    #   The +good_job $1+ command. $2
    desc :start, "Executes queued jobs."
    long_desc <<~DESCRIPTION
      Executes queued jobs.

      All options can be configured with environment variables.
      See option descriptions for the matching environment variable name.

      == Configuring queues

      Separate multiple queues with commas; exclude queues with a leading minus;
      separate isolated execution pools with semicolons and threads with colons.

    DESCRIPTION
    method_option :queues,
                  type: :string,
                  banner: "QUEUE_LIST",
                  desc: "Queues or queue pools to work from. (env var: GOOD_JOB_QUEUES, default: *)"
    method_option :threads,
                  type: :numeric,
                  banner: 'COUNT',
                  desc: "Default number of threads per pool to use for working jobs. (env var: GOOD_JOB_THREADS, default: 5)"
    method_option :max_threads,
                  type: :numeric,
                  banner: 'COUNT',
                  desc: "(DEPRECATED: use --threads) Default number of threads per pool to use for working jobs. (env var: GOOD_JOB_MAX_THREADS, default: 5)"
    method_option :subprocesses,
                  type: :numeric,
                  banner: 'COUNT',
                  desc: "Number of subprocesses to fork and supervise in cluster mode. 0 runs in the current process. (env var: GOOD_JOB_SUBPROCESSES, default: 0)"
    method_option :poll_interval,
                  type: :numeric,
                  banner: 'SECONDS',
                  desc: "Interval between polls for available jobs in seconds (env var: GOOD_JOB_POLL_INTERVAL, default: 10)"
    method_option :max_cache,
                  type: :numeric,
                  banner: 'COUNT',
                  desc: "Maximum number of scheduled jobs to cache in memory (env var: GOOD_JOB_MAX_CACHE, default: 10000)"
    method_option :shutdown_timeout,
                  type: :numeric,
                  banner: 'SECONDS',
                  desc: "Number of seconds to wait for jobs to finish when shutting down before stopping the thread. (env var: GOOD_JOB_SHUTDOWN_TIMEOUT, default: -1 (forever))"
    method_option :idle_timeout,
                  type: :numeric,
                  banner: 'SECONDS',
                  desc: 'Exit process when no jobs have been performed for this many seconds (env var: GOOD_JOB_IDLE_TIMEOUT, default: nil)'
    method_option :enable_cron,
                  type: :boolean,
                  desc: "Whether to run cron process (default: false)"
    method_option :daemonize,
                  type: :boolean,
                  desc: "Run as a background daemon (default: false)"
    method_option :pidfile,
                  type: :string,
                  desc: "Path to write daemonized Process ID (env var: GOOD_JOB_PIDFILE, default: tmp/pids/good_job.pid)"
    method_option :probe_port,
                  type: :numeric,
                  banner: 'PORT',
                  desc: "Port for http health check (env var: GOOD_JOB_PROBE_PORT, default: nil)"
    method_option :probe_handler,
                  type: :string,
                  desc: "Use 'webrick' to use WEBrick to handle probe server requests which is Rack compliant, otherwise default server that is not Rack compliant is used. (env var: GOOD_JOB_PROBE_HANDLER, default: nil)"
    method_option :queue_select_limit,
                  type: :numeric,
                  banner: 'COUNT',
                  desc: "The number of queued jobs to select when polling for a job to run. (env var: GOOD_JOB_QUEUE_SELECT_LIMIT, default: 1000)"

    # Starts the GoodJob process and runs jobs until it receives a signal to stop.
    #: -> void
    def start
      set_up_application!
      GoodJob.configuration.options.merge!(options.symbolize_keys)
      configuration = GoodJob.configuration
      systemd = GoodJob::SystemdService.new

      Daemon.new(pidfile: configuration.pidfile).daemonize if configuration.daemonize?

      if configuration.cluster?
        # A subprocess that exited because it was idle would just be replaced.
        if configuration.idle_timeout
          GoodJob.logger.warn(
            "GoodJob's idle_timeout is not supported in cluster mode (subprocesses: #{configuration.subprocesses}) and will be ignored."
          )
        end

        # In cluster mode the supervisor forks and supervises subprocesses,
        # each running its own capsule; it runs no capsule itself. The
        # supervisor owns its own signal handling and blocks until shut down.
        # It returns only once every subprocess has drained, so systemd is
        # notified from the supervisor's shutdown callback instead — otherwise
        # systemd would not learn of the shutdown until it had already finished.
        supervisor = GoodJob::Supervisor.new(configuration)
        systemd.start
        supervisor.start(on_shutdown: -> { systemd.stopping })
        systemd.stop
        return
      elsif configuration.subprocesses >= 1
        GoodJob.logger.warn(
          "GoodJob was configured to run #{configuration.subprocesses} subprocesses, but this platform does not support forking; GoodJob will run in a single process."
        )
        # {MultiScheduler} flattens the pools into `;`-delimited scheduler groups this process serves.
        GoodJob.logger.warn("GoodJob will run every queue pool in a single process as \"#{configuration.flattened_queue_string}\".") if configuration.flattened_queue_string != configuration.queue_string
      end

      capsule = GoodJob.capsule
      capsule.start
      systemd.start

      probe_port = configuration.probe_port
      if probe_port
        probe_server = GoodJob::ProbeServer.new(app: configuration.probe_app, port: probe_port, handler: configuration.probe_handler)
        probe_server.start
      end

      require 'concurrent/atomic/event'
      @stop_good_job_executable = Concurrent::Event.new
      %w[INT TERM].each do |signal|
        trap(signal) { Thread.new { @stop_good_job_executable.set }.join }
      end

      loop_wait = configuration.idle_timeout ? SHUTDOWN_EVENT_TIMEOUT_FOR_IDLE_TIMEOUT : SHUTDOWN_EVENT_TIMEOUT
      Kernel.loop do
        @stop_good_job_executable.wait(loop_wait)
        break if @stop_good_job_executable.set? || capsule.shutdown? || (configuration.idle_timeout && capsule.idle?(configuration.idle_timeout))
      end

      systemd.stop do
        capsule.shutdown(timeout: configuration.shutdown_timeout)
        probe_server&.stop
      end
    end

    default_task :start

    # @!macro thor.desc
    desc :cleanup_preserved_jobs, "Destroys preserved job records."
    long_desc <<~DESCRIPTION
      Manually destroys preserved job records.

      By default, GoodJob automatically destroys job records when the job is performed
      and this command is not required to be used.

    DESCRIPTION
    method_option :cleanup_succeeded_jobs_after,
                  type: :numeric,
                  banner: 'SECONDS',
                  desc: "Destroy succeeded records finished more than this many seconds ago (env var: GOOD_JOB_CLEANUP_SUCCEEDED_JOBS_AFTER, default: 1209600 (14 days))"
    method_option :cleanup_discarded_jobs_after,
                  type: :numeric,
                  banner: 'SECONDS',
                  desc: "Destroy discarded records finished more than this many seconds ago (env var: GOOD_JOB_CLEANUP_DISCARDED_JOBS_AFTER, default: same as --cleanup-succeeded-jobs-after)"
    method_option :before_seconds_ago,
                  type: :numeric,
                  banner: 'SECONDS',
                  hide: true,
                  desc: "Deprecated: use --cleanup-succeeded-jobs-after"
    method_option :discarded_before_seconds_ago,
                  type: :numeric,
                  banner: 'SECONDS',
                  hide: true,
                  desc: "Deprecated: use --cleanup-discarded-jobs-after"

    # Destroys preserved job records that finished before the given time.
    #: -> void
    def cleanup_preserved_jobs
      set_up_application!
      GoodJob.configuration.options.merge!(options.symbolize_keys)

      { before_seconds_ago: :cleanup_succeeded_jobs_after, discarded_before_seconds_ago: :cleanup_discarded_jobs_after }.each do |deprecated, replacement|
        next if options[deprecated].nil?

        GoodJob.deprecator.warn("The `--#{deprecated.to_s.dasherize}` option is deprecated and will be removed in the next major version. Use `--#{replacement.to_s.dasherize}` instead.")
      end

      GoodJob.cleanup_preserved_jobs
    end

    no_commands do
      # Load the current Rails application and configuration that the good_job
      # command-line tool should be working within.
      #
      # GoodJob components that need access to constants, classes, etc. from
      # Rails or from the application can be set up here.
      #: -> void
      def set_up_application!
        require RAILS_ENVIRONMENT_RB
        return unless GoodJob::CLI.log_to_stdout?

        $stdout.sync = true
        return if ActiveSupport::Logger.logger_outputs_to?(GoodJob.logger, $stdout)

        GoodJob::LogSubscriber.loggers << ActiveSupport::TaggedLogging.new(ActiveSupport::Logger.new($stdout))
        GoodJob::LogSubscriber.reset_logger
      end
    end
  end
end
