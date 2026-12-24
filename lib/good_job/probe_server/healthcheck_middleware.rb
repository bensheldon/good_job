# typed: true
# frozen_string_literal: true

require "rack"

module GoodJob
  class ProbeServer
    # Rack middleware that answers health check requests for the current process.
    class HealthcheckMiddleware
      # @param app The Rack app to call for paths this middleware does not handle.
      #: (untyped app) -> void
      def initialize(app)
        @app = app
      end

      # Answer a Rack request.
      # @param env Rack environment.
      # @return Rack response.
      #: (Hash[String, untyped] env) -> [Integer, Hash[String, String], Array[String]]
      def call(env)
        case Rack::Request.new(env).path
        when '/', '/status'
          [200, {}, ["OK"]]
        when '/status/started'
          started = GoodJob::Scheduler.instances.any? && GoodJob::Scheduler.instances.all?(&:running?)
          started ? [200, {}, ["Started"]] : [503, {}, ["Not started"]]
        when '/status/connected'
          connected = GoodJob::Scheduler.instances.any? && GoodJob::Scheduler.instances.all?(&:running?) &&
                      GoodJob::Notifier.instances.any? && GoodJob::Notifier.instances.all?(&:connected?)
          connected ? [200, {}, ["Connected"]] : [503, {}, ["Not connected"]]
        else
          @app.call(env)
        end
      end
    end
  end
end
