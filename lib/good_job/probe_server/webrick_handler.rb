# typed: true
# frozen_string_literal: true

require "concurrent/future"

module GoodJob
  class ProbeServer
    class WebrickHandler
      # Create a handler that serves a Rack app with WEBrick.
      # @param app The Rack app to serve.
      # @param options Accepts +:port+ and +:logger+.
      #: (untyped app, ?Hash[Symbol, untyped] options) -> void
      def initialize(app, options = {})
        @app    = app
        @port   = options[:port]
        @logger = options[:logger]

        # Workaround for rack >= 3.1.x as auto-loading of rack/handler was removed.
        # We should move to rackup in the long run.
        # See https://github.com/rack/rack/pull/1937.
        @handler = begin
          require 'rackup/handler'
          ::Rackup::Handler.get('webrick')
        rescue LoadError
          require "rack/handler"
          ::Rack::Handler.get('webrick')
        end
      end

      # Shut down the WEBrick server.
      #: () -> void
      def stop
        @handler&.shutdown
      end

      # Closes this process's copy of the sockets, for a process that inherited them across a fork.
      # Best effort: WEBrick binds on its own thread, so there may not be anything to close yet.
      #: () -> void
      def close_socket
        server = @handler&.instance_variable_get(:@server)
        server&.listeners&.each { |socket| socket.close unless socket.closed? }
      end

      # Whether the WEBrick server is running.
      #: () -> bool
      def running?
        @handler&.instance_variable_get(:@server)&.status == :Running
      end

      # No-op: WEBrick binds when its server starts, on the thread {#build_future} returns.
      #: () -> nil
      def listen
        nil
      end

      # Build a future that runs the WEBrick server when executed.
      # @return The unstarted future.
      #: () -> Concurrent::Future
      def build_future
        Concurrent::Future.new(args: [@handler, @port, GoodJob.logger]) do |thr_handler, thr_port, thr_logger|
          thr_handler.run(@app, Port: thr_port, Host: '0.0.0.0', Logger: thr_logger, AccessLog: []) do |server|
            # WEBrick's IPv6 sockets don't accept IPv4 connections, so it needs one for each.
            server.listen('::', thr_port)
          rescue SystemCallError, SocketError, IOError => e
            thr_logger.info "Probe server is not listening separately on IPv6: #{e.message}"
          end
        end
      end
    end
  end
end
