# typed: true
# frozen_string_literal: true

require "concurrent/atomic/atomic_boolean"
require "concurrent/future"
require "socket"

module GoodJob
  class ProbeServer
    # A minimal HTTP server for the probe server, used when WEBrick is not available.
    class SimpleHandler
      SOCKET_READ_TIMEOUT = 5 # in seconds
      CLIENT_READ_TIMEOUT = 1 # in seconds
      MAX_REQUEST_LINE_LENGTH = 8192 # in bytes

      # @param app The Rack app that handles requests.
      # @param options Options that include +:port+ and +:logger+.
      #: (untyped app, ?Hash[Symbol, untyped] options) -> void
      def initialize(app, options = {})
        @app    = app
        @port   = options[:port]
        @logger = options[:logger]

        @running = Concurrent::AtomicBoolean.new(false)
      end

      # Stops serving requests and closes the socket.
      #: () -> void
      def stop
        @running.make_false
        @server&.close
      end

      # Closes this process's copy of the socket, for a process that inherited it across a fork.
      #: () -> void
      def close_socket
        @server&.close
      end

      # Whether the server is accepting requests.
      #: () -> bool
      def running?
        @running.true?
      end

      # Binds the listening socket, before the thread that serves it is started, so
      # that a process forking afterwards can reliably close its inherited copy.
      #: () -> void
      def listen
        @server = bind_all_interfaces
        @running.make_true
      rescue StandardError => e
        @logger.error "Failed to start server: #{e}"
      end

      # Builds a future that serves requests when it is executed.
      #: () -> Concurrent::Future
      def build_future
        Concurrent::Future.new { run }
      end

      private

      # Binds the port on every interface. A socket bound to +::+ also accepts IPv4 connections.
      #: () -> TCPServer
      def bind_all_interfaces
        TCPServer.new('::', @port)
      rescue SystemCallError, SocketError
        TCPServer.new('0.0.0.0', @port) # IPv6 is not available
      end

      # Serves requests until the server stops.
      #: () -> void
      def run
        handle_connections if @running.true?
      rescue StandardError => e
        @logger.error "Server encountered an error: #{e.class} - #{e}"
      ensure
        stop
      end

      # Accepts connections and handles each one while the server is running.
      #: () -> void
      def handle_connections
        while @running.true?
          begin
            ready_sockets, = IO.select([@server], nil, nil, SOCKET_READ_TIMEOUT)
            next unless ready_sockets

            client = @server.accept_nonblock
            handle_client(client)
          rescue IO::WaitReadable, Errno::EINTR
            retry # on transient errors
          rescue Errno::EBADF, IOError
            break if @server&.closed? # Server shut down - stop

            raise
          end
        end
      end

      # Reads a request from a client and writes the response.
      # @param client The client socket.
      #: (TCPSocket client) -> void
      def handle_client(client)
        request_line = read_request_line(client)
        return unless request_line

        env = parse_request(request_line)
        if env
          status, headers, body = @app.call(env)
          respond(client, status, headers, body)
        else
          respond(client, 400, { "Content-Type" => "text/plain" }, ["Bad Request"])
        end
      rescue Errno::EPIPE, Errno::ECONNRESET
        nil # Client disconnected - continue
      rescue StandardError => e
        @logger.error "Server failed to handle request: #{e.class} - #{e}"
      ensure
        client.close
      end

      # Reads the request line without blocking longer than CLIENT_READ_TIMEOUT,
      # so that an idle or slow client can't stall the server.
      # @param client The client socket.
      # @return The request line, or +nil+ if the read timed out or the line was too long.
      #: (TCPSocket client) -> String?
      def read_request_line(client)
        deadline = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC) + CLIENT_READ_TIMEOUT
        buffer = +""
        until buffer.include?("\n")
          return if buffer.bytesize > MAX_REQUEST_LINE_LENGTH

          # Sorbet's IO#read_nonblock signature is missing the +exception:+ keyword.
          socket = client #: as untyped
          chunk = socket.read_nonblock(1024, exception: false)
          case chunk
          when :wait_readable
            remaining = deadline - ::Process.clock_gettime(::Process::CLOCK_MONOTONIC)
            return if remaining <= 0 || IO.select([client], nil, nil, remaining).nil?
          when nil
            break # EOF
          else
            buffer << chunk
          end
        end
        buffer.lines.first
      end

      # Builds a minimal Rack environment from an HTTP request line.
      # @param request The HTTP request line.
      # @return The Rack environment, or +nil+ if the request line is invalid.
      #: (String request) -> Hash[String, String]?
      def parse_request(request)
        method, full_path = request.split
        return if method.nil? || full_path.nil?

        path, query = full_path.split('?', 2)
        { 'REQUEST_METHOD' => method, 'PATH_INFO' => path, 'QUERY_STRING' => query || '' }
      end

      # Writes an HTTP response to the client.
      # @param client The client socket.
      # @param status The HTTP status code.
      # @param headers The response headers.
      # @param body The parts of the response body.
      #: (TCPSocket client, Integer status, Hash[String, String] headers, Enumerable[untyped] body) -> void
      def respond(client, status, headers, body)
        client.write "HTTP/1.1 #{status}\r\n"
        headers.each { |key, value| client.write "#{key}: #{value}\r\n" }
        client.write "\r\n"
        body.each { |part| client.write part.to_s }
      end
    end
  end
end
