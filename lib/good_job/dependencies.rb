# typed: true
# frozen_string_literal: true

module GoodJob # :nodoc:
  # Extends GoodJob module to track Rails boot dependencies.
  module Dependencies
    extend ActiveSupport::Concern

    included do
      #: self as singleton(GoodJob) & GoodJob::Dependencies::ClassMethods
      mattr_accessor :_framework_ready, default: false
    end

    # Class methods added to the GoodJob module.
    # @requires_ancestor: singleton(GoodJob)
    module ClassMethods
      # Whether Rails framework has sufficiently initialized to enable Async execution.
      #: () -> bool
      def async_ready?
        Rails.application.initialized? || _framework_ready
      end

      # Starts any async adapters that are waiting for Rails to initialize.
      #: () -> void
      def _start_async_adapters
        return unless async_ready?

        ActiveJob::Base.queue_adapter # Ensure Active Job is initialized
        GoodJob::Adapter.instances
                        .select(&:execute_async?)
                        .reject(&:async_started?)
                        .each(&:start_async)
      end
    end
  end
end
