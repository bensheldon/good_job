# typed: true
# frozen_string_literal: true

module GoodJob
  class Reactor
    class Resource
      # The life of one resource, from start to finish. Its state changes
      # only on the reactor thread.
      class Generation
        STATES = %i[promoting current retiring finished].freeze

        # The Outcome: how the generation ended. Nil before its outcome.
        #: Outcome?
        attr_accessor :outcome

        #: Resource
        attr_reader :resource

        #: Symbol
        attr_reader :state

        #: Exception?
        attr_reader :fault_error

        #: untyped
        attr_accessor :value

        #: (Resource resource, Loop loop) -> void
        def initialize(resource, loop)
          @resource = resource
          @loop = loop
          @state = :promoting
          @value = nil
          @fault_error = nil
          @outcome = nil
          @created_at = loop.clock.now
          @claims_count = Concurrent::AtomicFixnum.new(0)
          @queued_count = Concurrent::AtomicFixnum.new(0)
          @handles = []
          @error_handlers = []
        end

        #: () -> Float
        def age
          @loop.clock.now - @created_at
        end

        # Whether its resource is safe to use: it has not finished and has no fault.
        #: () -> bool
        def active?
          @state != :finished && !fault? #: as bool
        end

        #: () -> bool
        def fault?
          !@fault_error.nil?
        end

        #: () -> bool
        def current?
          @state == :current
        end

        #: () -> bool
        def finished?
          @state == :finished
        end

        #: () -> Integer
        def claims_count
          @claims_count.value
        end

        # @!visibility private
        #: () -> Integer
        def queued_count
          @queued_count.value
        end

        # Posts a task pinned to this generation. It receives the generation, and is
        # skipped if the generation has been finished by the time it runs.
        #: () { (Generation) -> untyped } -> Result
        def post(&block)
          result = Result.new
          @queued_count.increment
          begin
            @loop.dispatch do
              @queued_count.decrement
              perform(result) { block.call(self) }
              @resource.check_drain(self)
            end
          rescue NotRunningError
            @queued_count.decrement
            raise
          end
          result
        end

        # Calls the block whenever `io` is readable, until finished.
        #: (IO io) { (Generation) -> untyped } -> Loop::Watcher
        def watch(io, &block)
          track(@loop.watch(io) { perform { block.call(self) } })
        end

        #: ((Numeric | ActiveSupport::Duration) seconds, ?jitter: Numeric) { (Generation) -> untyped } -> Loop::Timer
        def every(seconds, jitter: 0, &block)
          track(@loop.every(seconds, jitter: jitter) { perform { block.call(self) } })
        end

        # Returns a Claim; with a block, yields it and releases it afterward.
        #: () ?{ (Claim) -> untyped } -> untyped
        def claim(&block)
          raise ClaimRefusedError, "#{inspect} cannot take new claims" unless accepting_claims?

          @claims_count.increment
          claim = Claim.new(self)
          return claim unless block_given?

          begin
            yield claim
          ensure
            claim.release
          end
        end

        # Marks the generation broken. It is finished on the reactor thread.
        #: (Exception error) -> void
        def fault(error)
          return if fault?

          @fault_error = error
          @loop.defer { @resource.handle_fault(self) }
          nil
        end

        # Errors raised by this generation's watchers and timers.
        #: () { (Exception) -> untyped } -> self
        def on_error(&block)
          @error_handlers << block
          self
        end

        #: () -> String
        def inspect
          "#{["#<#{self.class.name}", @resource.name&.inspect, @state, ("fault" if fault?)].compact.join(" ")}>"
        end

        # @!visibility private
        # Runs the block for this generation inside the `Resource`'s around_task
        # hooks. With a result, resolves it; without one, reports errors.
        #: (?Result? result) { () -> untyped } -> untyped
        def perform(result = nil, &block)
          return result&.skip unless active?

          ran = false #: bool
          value = nil #: untyped
          @resource.around_task_chain(self) do
            ran = true
            value = yield
          end
          if result
            ran ? result.fulfill(value, self) : result.skip
          end
        rescue Exception => e # rubocop:disable Lint/RescueException
          result ? result.reject(e, self) : report_error(e)
        end

        # @!visibility private
        #: () -> void
        def release_claim
          @claims_count.decrement
          @loop.defer { @resource.check_drain(self) }
        end

        # @!visibility private
        #: (Symbol state) -> Symbol
        def state=(state)
          raise ArgumentError, "unknown state #{state.inspect}" unless STATES.include?(state)

          @state = state
        end

        # @!visibility private
        #: (Exception error) -> Exception
        def fault_error=(error)
          @fault_error ||= error # rubocop:disable Naming/MemoizedInstanceVariableName
        end

        # @!visibility private
        #: () -> void
        def finished!
          @handles.each(&:cancel)
          @handles.clear
          @state = :finished
        end

        private

        #: () -> bool
        def accepting_claims?
          active? && @resource.running? && @state != :retiring
        end

        #: [H] (H handle) -> H
        def track(handle)
          @handles << handle
          handle
        end

        #: (Exception error) -> void
        def report_error(error)
          if @error_handlers.empty?
            @loop.report_error(error)
          else
            @error_handlers.each { |handler| handler.call(error) }
          end
        end
      end
    end
  end
end
