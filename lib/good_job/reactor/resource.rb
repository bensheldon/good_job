# typed: true
# frozen_string_literal: true

module GoodJob
  class Reactor
    # Manages a resource, for example a database connection: opens it, replaces
    # it, and closes it. Each time, it starts a new generation. One generation
    # is current, and retiring ones finish when they are drained. Lifecycle
    # methods run only on the reactor thread.
    class Resource
      # Starts a new generation immediately after each fault.
      DEFAULT_ON_FAULT = ->(_generation, _faults) { 0 }

      #: Symbol | String | nil
      attr_reader :name

      #: Float?
      attr_reader :retirement_age

      #: Reactor
      attr_reader :reactor

      #: (Reactor reactor, Loop loop, (Symbol | String)? name, retirement_age: untyped, on_fault: Proc | Method, exclusive: bool) -> void
      def initialize(reactor, loop, name, retirement_age:, on_fault:, exclusive:)
        @reactor = reactor
        @loop = loop
        @name = name
        @retirement_age = retirement_age&.to_f
        @on_fault = on_fault
        @faults = 0
        @exclusive = exclusive
        @start_hooks = []
        @promotion_hooks = []
        @finish_hooks = []
        @task_hooks = []
        @failure_handlers = []
        @current = nil
        @retiring = []
        @pending = []
        @timers = []
        @add_timer = nil
        @recurring = []
        @awaiting_finish = nil
        @running = false
        @failed = false
        @stop_reason = :stop
        @stop_error = nil
        @last_promoted = nil
      end

      #: () -> bool
      def exclusive?
        @exclusive
      end

      # Whether a failure stopped the `Resource`. `restart`, or the next start of
      # the reactor, starts it again.
      #: () -> bool
      def failed?
        @failed
      end

      # Fails the `Resource`: finishes all its generations regardless of claims,
      # skips its waiting tasks, stops it, and calls the failure handlers of the
      # reactor. The other `Resource`s continue.
      #: (Exception error) -> void
      def fail!(error)
        @loop.dispatch { fail_now(error) }
        nil
      end

      # Starts a failed `Resource` again. It does nothing if the `Resource` did not
      # fail, or if the reactor is stopping.
      #: () -> Result
      def restart
        @loop.post { start! if @failed }
      end

      #: () { (^() -> untyped start, Generation generation) -> untyped } -> self
      def around_start(&block)
        @start_hooks << block
        self
      end

      #: () { (^() -> untyped promotion, Generation? previous_generation, Generation? next_generation) -> untyped } -> self
      def around_promotion(&block)
        @promotion_hooks << block
        self
      end

      #: () { (^() -> untyped finish, Generation generation) -> untyped } -> self
      def around_finish(&block)
        @finish_hooks << block
        self
      end

      #: () { (^() -> untyped task, Generation generation) -> untyped } -> self
      def around_task(&block)
        @task_hooks << block
        self
      end

      # Called on the reactor thread after this `Resource` fails, with the error,
      # before the failure handlers of the reactor. For example, call `restart`
      # here, or from a timer.
      #: () { (Exception) -> untyped } -> self
      def on_failure(&block)
        @failure_handlers << block
        self
      end

      #: () -> Generation?
      def current_generation
        @current
      end

      #: () -> Array[Generation]
      def retiring_generations
        @retiring.dup
      end

      # Posts a task to the current generation. It receives the `Resource`. A task posted
      # while there is no current generation waits for the next promotion.
      #: () { (Resource) -> untyped } -> Result
      def post(&block)
        result = Result.new
        @loop.dispatch do
          if (current = @current)
            current.perform(result) { block.call(self) }
          elsif @running
            @pending << [block, result]
          else
            result.skip
          end
        end
        result
      end

      # The resource of the current generation. Only on the reactor thread.
      #: () -> untyped
      def value
        current!.value
      end

      # A claim on the current generation. Only on the reactor thread.
      #: () ?{ (Claim) -> untyped } -> untyped
      def claim(&block)
        generation = current!
        return generation.claim unless block

        generation.claim(&block)
      end

      # Runs the block on whichever generation is current, every `seconds`, while
      # the reactor is running. It receives the `Resource`.
      #: ((Numeric | ActiveSupport::Duration) seconds, ?jitter: Numeric) { (Resource) -> untyped } -> self
      def every(seconds, jitter: 0, &block)
        @recurring << [seconds, jitter, block]
        @loop.dispatch { start_recurring(seconds, jitter, block) } if @loop.running?
        self
      end

      #: () -> String
      def inspect
        "#{["#<#{self.class.name}", @name&.inspect].compact.join(" ")}>"
      end

      # @!visibility private
      #: (Generation generation) { () -> untyped } -> untyped
      def around_task_chain(generation, &block)
        return block.call if @task_hooks.empty?

        Middleware.call(@task_hooks, [generation], &block)
      end

      # @!visibility private
      #: () -> void
      def start!
        @stop_reason = :stop
        @stop_error = nil
        @running = true
        @failed = false
        @last_promoted = nil
        @recurring.each { |(seconds, jitter, block)| start_recurring(seconds, jitter, block) }
        start_next(nil)
      end

      # @!visibility private
      # Whether the `Resource` is running: starting, promoting, and taking
      # claims. False once stopping has begun.
      #: () -> bool
      def running?
        @running
      end

      # @!visibility private
      # Whether the `Resource` is stopped and has no open generation or waiting task.
      # A running `Resource` in a gap is not finished.
      #: () -> bool
      def finished?
        !@running && @current.nil? && @retiring.empty? && @pending.empty?
      end

      # @!visibility private
      # Begins stopping: stops rotating and starting, refuses new claims and
      # new tasks, skips tasks waiting for a generation, retires the current
      # generation with no successor, and finishes retiring generations as
      # they drain.
      #: () -> void
      def begin_stop!
        # A stop ends the failure. Thus restart does nothing during a stop.
        @failed = false
        return unless @running

        @running = false
        @timers.each(&:cancel)
        @timers.clear
        cancel_add
        skip_pending
        # The last promoted generation is retired with no successor. In a gap it
        # has already faulted, or is retiring during an exclusive rotation.
        if @last_promoted
          begin
            promote(@last_promoted, nil)
          rescue Exception => e # rubocop:disable Lint/RescueException
            @loop.report_error(e)
          end
        end
        @current = nil
        @retiring.dup.each { |generation| check_drain(generation) }
        @reactor.check_finished
      end

      # @!visibility private
      # Finishes every generation, regardless of claims, and skips tasks
      # waiting for one.
      # `reason` is the reason of the outcomes: :stop at the timeout of a stop,
      # or :failure with its error.
      #: (?Symbol reason, ?Exception? error) -> void
      def finish_all!(reason = :stop, error = nil)
        @stop_reason = reason
        @stop_error = error
        begin_stop!
        cancel_add
        skip_pending
        [@current, *@retiring].compact.each { |generation| finish(generation, reason, error) }
        @current = nil
        @retiring.clear
      end

      # @!visibility private
      #: (Generation generation) -> void
      def handle_fault(generation)
        return if generation.state == :finished

        was_current = generation.equal?(@current)
        awaited = generation.equal?(@awaiting_finish)
        @current = nil if was_current
        @retiring.delete(generation)
        @awaiting_finish = nil if awaited
        finish(generation, :fault, generation.fault_error)
        after_fault(generation, generation) if @running && (was_current || awaited)
      end

      # @!visibility private
      # Finishes a retiring generation once it is drained.
      #: (Generation generation) -> void
      def check_drain(generation)
        return unless generation.state == :retiring
        return unless generation.claims_count.zero? && generation.queued_count.zero?

        @retiring.delete(generation)
        @running ? finish(generation, :retired) : finish(generation, @stop_reason, @stop_error)
        return unless generation.equal?(@awaiting_finish)

        @awaiting_finish = nil
        start_next(generation) if @running
      end

      private

      #: (Exception error) -> void
      def fail_now(error)
        return unless @running

        finish_all!(:failure, error)
        @failed = true
        @failure_handlers.each do |handler|
          handler.call(error)
        rescue Exception => e # rubocop:disable Lint/RescueException
          @loop.report_error(e)
        end
        @reactor.report_failure(error, self)
      end

      #: () -> void
      def cancel_add
        @add_timer&.cancel
        @add_timer = nil
        @awaiting_finish = nil
      end

      #: () -> void
      def skip_pending
        @pending.each { |(_block, result)| result.skip }
        @pending.clear
      end

      #: () -> Generation
      def current!
        raise WrongThreadError, "#{inspect} uses its current generation only on the reactor thread" unless @loop.on_thread?

        @current || raise(NoCurrentGenerationError, "#{inspect} has no current generation")
      end

      #: ((Numeric | ActiveSupport::Duration) seconds, Numeric jitter, Proc block) -> void
      def start_recurring(seconds, jitter, block)
        @timers << @loop.every(seconds, jitter: jitter) { @current&.perform { block.call(self) } }
      end

      #: (Generation? old) -> void
      def start_next(old)
        generation = start_generation
        if generation.fault?
          after_fault(old, generation)
        else
          promote(old, generation)
        end
      end

      # Calls on_fault with the faulted generation and the number of faults in a
      # row, and starts a new generation after the delay it returns. A nil delay
      # starts none. The new delay replaces a start that is already scheduled, for
      # example the retry of a failed rotation.
      #: (Generation? old, Generation faulted) -> void
      def after_fault(old, faulted)
        cancel_add
        @faults += 1
        delay = @on_fault.call(faulted, @faults)
        return unless delay && @running

        @add_timer = @loop.after(delay) do
          @add_timer = nil
          start_next(old) if @running
        end
      rescue Exception => e # rubocop:disable Lint/RescueException
        fail_now(e) if @running
      end

      # Returns the started generation, which has faulted if its start failed.
      #: () -> Generation
      def start_generation
        generation = Generation.new(self, @loop)
        begin
          reached = Middleware.call(@start_hooks, [generation])
          raise IncompleteHookError, "around_start did not call start" unless reached

          fault_error = generation.fault_error
          raise fault_error if fault_error
        rescue Exception => e # rubocop:disable Lint/RescueException
          generation.fault_error = e
          finish(generation, :fault, generation.fault_error)
        end
        generation
      end

      #: (Generation? previous_generation, Generation? next_generation) -> void
      def promote(previous_generation, next_generation)
        reached = Middleware.call(@promotion_hooks, [previous_generation, next_generation]) do
          if previous_generation && previous_generation.state == :current
            previous_generation.state = :retiring
            @retiring << previous_generation
          end
          @current = next_generation
          next_generation&.state = :current
          @last_promoted = next_generation
        end
        raise IncompleteHookError, "around_promotion did not call promotion" unless reached
      rescue Exception => e # rubocop:disable Lint/RescueException
        finish(next_generation, :failure, e) if next_generation && !next_generation.equal?(@current)
        raise unless @running

        fail_now(e)
      else
        return unless next_generation

        @faults = 0
        flush_pending
        schedule_rotation(next_generation)
        check_drain(previous_generation) if previous_generation
      end

      #: (Generation generation, Symbol reason, ?Exception? error) -> void
      def finish(generation, reason, error = nil)
        return if generation.state == :finished

        generation.outcome = Generation::Outcome.new(
          reason: reason,
          claims_count: generation.claims_count,
          queued_count: generation.queued_count,
          error: error
        )
        begin
          Middleware.call(@finish_hooks, [generation])
        rescue Exception => e # rubocop:disable Lint/RescueException
          @loop.report_error(e)
        ensure
          generation.finished!
        end
        @reactor.check_finished unless @running
      end

      #: () -> void
      def flush_pending
        current = @current or return
        pending = @pending
        @pending = []
        pending.each { |(block, result)| current.perform(result) { block.call(self) } }
      end

      #: (Generation generation) -> void
      def schedule_rotation(generation)
        retirement_age = @retirement_age or return

        @timers.reject!(&:canceled?)
        @timers << @loop.after(retirement_age) { rotate(generation) }
      end

      #: (Generation generation) -> void
      def rotate(generation)
        return unless @running && generation.equal?(@current)

        if exclusive?
          @current = nil
          generation.state = :retiring
          @retiring << generation
          @awaiting_finish = generation
          check_drain(generation)
        else
          start_next(generation)
        end
      end
    end
  end
end
