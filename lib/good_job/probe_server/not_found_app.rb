# typed: true
# frozen_string_literal: true

module GoodJob
  class ProbeServer
    # Rack app that answers every request with a 404 response.
    module NotFoundApp
      # Answer a Rack request with a 404 response.
      # @param _env Rack environment.
      # @return Rack response.
      #: (Hash[String, untyped] _env) -> [Integer, Hash[String, String], Array[String]]
      def self.call(_env)
        [404, {}, ["Not found"]]
      end
    end
  end
end
