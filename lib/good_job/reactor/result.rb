# typed: true
# frozen_string_literal: true

module GoodJob
  class Reactor
    # The result of a posted task, returned immediately. Reading it waits until the
    # task has run, failed, or been skipped.
    class Result
      #: Resource::Generation?
      attr_reader :generation

      #: () -> void
      def initialize
        @future = Concurrent::Promises.resolvable_future
        @generation = nil
      end

      #: () -> bool
      def resolved?
        @future.resolved?
      end

      # Waits up to `timeout` seconds (forever when nil). Returns whether resolved.
      #: (?Numeric? timeout) -> bool
      def wait(timeout = nil)
        timeout ? @future.wait(timeout) : @future.wait
        resolved?
      end

      #: () -> bool
      def ok?
        resolution.first == :ok
      end

      #: () -> bool
      def failed?
        resolution.first == :failed
      end

      #: () -> bool
      def skipped?
        resolution.first == :skipped
      end

      #: () -> untyped
      def value
        ok? ? resolution.last : nil
      end

      #: () -> Exception?
      def error
        failed? ? resolution.last : nil
      end

      # The value; raises the error if failed, or SkippedError if skipped.
      #: () -> untyped
      def value!
        failure = error
        raise failure if failure
        raise SkippedError, "work was skipped" if skipped?

        value
      end

      #: () -> String
      def inspect
        state = resolved? ? resolution.first : :pending
        "#<#{self.class.name} #{state}>"
      end

      # @!visibility private
      #: (untyped value, ?Resource::Generation? generation) -> self
      def fulfill(value, generation = nil)
        resolve(:ok, value, generation)
      end

      # @!visibility private
      #: (Exception error, ?Resource::Generation? generation) -> self
      def reject(error, generation = nil)
        resolve(:failed, error, generation)
      end

      # @!visibility private
      #: () -> self
      def skip
        resolve(:skipped, nil, nil)
      end

      private

      #: (Symbol state, untyped payload, Resource::Generation? generation) -> self
      def resolve(state, payload, generation)
        @generation = generation
        @future.fulfill([state, payload], false)
        self
      end

      # The future is only ever fulfilled, so waiting for its value never yields
      # nil.
      #: () -> [Symbol, untyped]
      def resolution
        _ = @future.value
      end
    end
  end
end
