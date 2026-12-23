# typed: true
# frozen_string_literal: true

require "concurrent/errors"
require "rack"

module GoodJob
  # Serves health check endpoints over HTTP on a background thread.
  class ProbeServer
    # Reports errors raised by the server's future.
    # @param time Time the future finished.
    # @param output Value returned by the future.
    # @param thread_error Error raised by the future, if any.
    #: (Time time, untyped output, Exception? thread_error) -> void
    def self.task_observer(time, output, thread_error) # rubocop:disable Lint/UnusedMethodArgument
      return if thread_error.is_a? Concurrent::CancelledOperationError

      GoodJob._on_thread_error(thread_error) if thread_error
    end

    # Rack app that reports the health of the current process.
    #: -> Rack::Builder
    def self.default_app
      ::Rack::Builder.new do
        use GoodJob::ProbeServer::HealthcheckMiddleware
        run GoodJob::ProbeServer::NotFoundApp
      end
    end

    # Rack app for a supervisor in cluster mode; reports cluster-wide health
    # instead of the current process's (empty) scheduler/notifier state.
    # @param supervisor The supervisor to report on.
    #: (GoodJob::Supervisor supervisor) -> Rack::Builder
    def self.cluster_app(supervisor)
      ::Rack::Builder.new do
        use GoodJob::ProbeServer::ClusterHealthcheckMiddleware, supervisor
        run GoodJob::ProbeServer::NotFoundApp
      end
    end

    # @param port Port to listen on.
    # @param handler Web server to use: +:webrick+ or +nil+ for GoodJob's own server.
    # @param app Rack app to serve. Defaults to {.default_app}.
    #: (port: Integer, ?handler: Symbol?, ?app: untyped) -> void
    def initialize(port:, handler: nil, app: nil)
      app ||= self.class.default_app
      @handler = build_handler(port: port, handler: handler, app: app)
    end

    # Binds the port and starts serving requests on a background thread.
    #: -> void
    def start
      @handler.listen
      @future = @handler.build_future
      @future.add_observer(self.class, :task_observer)
      @future.execute
    end

    # Whether the server is accepting requests.
    #: -> bool?
    def running?
      @handler&.running?
    end

    # Stops the server and waits for its thread to exit.
    #: -> void
    def stop
      @handler&.stop
      @future&.value # wait for Future to exit
    end

    # Closes this process's copy of the listening socket without stopping the server,
    # for a process that inherited it across a +fork+ (see {GoodJob::Supervisor}).
    #: -> void
    def close_socket
      @handler&.close_socket
    end

    # Builds the web server for the given handler name.
    # Unsupported handlers fall back to GoodJob's own server with a deprecation warning.
    # @param port Port to listen on.
    # @param handler Web server to use: +:webrick+ or +nil+ for GoodJob's own server.
    # @param app Rack app to serve.
    #: (port: Integer, handler: Symbol?, app: untyped) -> (SimpleHandler | WebrickHandler)
    def build_handler(port:, handler:, app:)
      case handler
      when :webrick
        begin
          require "webrick"
          WebrickHandler.new(app, port: port, logger: GoodJob.logger)
        rescue LoadError
          GoodJob.deprecator.warn(<<~MSG)
            `probe_handler: :webrick` is specified but WEBrick is not in the load path, so GoodJob's own webserver is used instead.
            Add `gem "webrick"` to your Gemfile. This fallback is deprecated and will raise in the next release.
          MSG
          SimpleHandler.new(app, port: port, logger: GoodJob.logger)
        end
      when nil
        SimpleHandler.new(app, port: port, logger: GoodJob.logger)
      else
        GoodJob.deprecator.warn(<<~MSG)
          `probe_handler: #{handler.inspect}` is not supported, so GoodJob's own webserver is used instead.
          Specify `:webrick` or `nil`. This fallback is deprecated and will raise in the next release.
        MSG
        SimpleHandler.new(app, port: port, logger: GoodJob.logger)
      end
    end
  end
end
