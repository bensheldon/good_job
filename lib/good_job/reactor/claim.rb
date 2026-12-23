# typed: true
# frozen_string_literal: true

module GoodJob
  class Reactor
    # Keeps a generation from being finished until released, for state left
    # on its resource that must outlive a task.
    class Claim
      #: Resource::Generation
      attr_reader :generation

      #: (Resource::Generation generation) -> void
      def initialize(generation)
        @generation = generation
        @released = Concurrent::AtomicBoolean.new(false)
      end

      # Posts a task pinned to the claim's generation.
      #: () { (Resource::Generation) -> untyped } -> Result
      def post(&block)
        raise ClaimReleasedError, "claim has been released" if released?

        @generation.post(&block)
      end

      #: () -> void
      def release
        @generation.release_claim if @released.make_true
        nil
      end

      #: () -> bool
      def released?
        @released.true?
      end
    end
  end
end
