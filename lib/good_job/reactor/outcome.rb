# typed: true
# frozen_string_literal: true

module GoodJob
  class Reactor
    class Resource
      class Generation
        # How a generation ended: why the reactor finished it, and whether it
        # was drained.
        class Outcome
          REASONS = %i[retired stop fault failure].freeze

          # Why the reactor finished the generation:
          # * :retired: it retired, and it was drained.
          # * :stop: the reactor stopped.
          # * :fault: it has a fault, also when around_start raised.
          # * :failure: the `Resource` has a failure.
          #: Symbol
          attr_reader :reason

          # What the generation still had at its finish.
          #: Integer
          attr_reader :claims_count

          #: Integer
          attr_reader :queued_count

          # The error of the fault or the failure, or nil.
          #: Exception?
          attr_reader :error

          #: (reason: Symbol, claims_count: Integer, queued_count: Integer, ?error: Exception?) -> void
          def initialize(reason:, claims_count:, queued_count:, error: nil)
            raise ArgumentError, "unknown outcome reason #{reason.inspect}" unless REASONS.include?(reason)

            @reason = reason
            @claims_count = claims_count
            @queued_count = queued_count
            @error = error
          end

          # Whether the generation had no claims and no queued tasks. This can be
          # false after a fault, a failure, or the timeout of a stop.
          #: () -> bool
          def drained?
            claims_count.zero? && queued_count.zero?
          end

          #: () -> String
          def inspect
            "#<#{self.class.name} #{reason}#{" drained" if drained?}>"
          end
        end
      end
    end
  end
end
