# typed: true
# frozen_string_literal: true

require "concurrent/atomic/atomic_boolean"
require "concurrent/atomic/atomic_fixnum"
require "concurrent/atomic/event"
require "concurrent/promises"
require_relative "reactor/errors"
require_relative "reactor/clock"
require_relative "reactor/result"
require_relative "reactor/middleware"
require_relative "reactor/loop"
require_relative "reactor/claim"
require_relative "reactor/generation"
require_relative "reactor/outcome"
require_relative "reactor/resource"

module GoodJob
  # Vendored from https://github.com/bensheldon/pebble_bed at commit cdf85a65.
  #
  # A set of `Resource`s sharing one loop and one thread, started and stopped
  # together.
  class Reactor
    #: String
    attr_reader :name

    #: Loop
    attr_reader :loop

    #: Numeric?
    attr_reader :forced_finish_timeout

    # `forced_finish_timeout` is the number of seconds that a stop waits for
    # the reactor thread after it finishes the remaining generations by force. A
    # finish hook can block. The default, nil, waits until the forced finish is
    # complete. After a limit, `stop` returns false, and `wait_for_stop` waits
    # for the thread.
    #: (?name: String, ?clock: untyped, ?forced_finish_timeout: Numeric?) -> void
    def initialize(name: "pebble_bed", clock: Clock.new, forced_finish_timeout: nil)
      @forced_finish_timeout = forced_finish_timeout
      @name = name
      @loop = Loop.new(name: name, clock: clock)
      @resources = []
      @failure_handlers = []
      @transition = Mutex.new
      @starts = 0
      @resources_started = false
      @run = 0
      @finished = Concurrent::Event.new
      @stop_when_finished = nil
    end

    # `name` is an optional label for logs, errors, and inspection; it need not
    # be unique.
    #
    # `retirement_age` is the number of seconds (anything responding to `to_f`)
    # after which the current generation starts retiring and a new one is
    # started; nil never rotates.
    #
    # `on_fault` is called on the reactor thread after each fault, with the
    # faulted generation and the number of faults in a row (reset by a
    # successful promotion). It returns the number of seconds to wait before
    # starting a new generation, or nil to start none; it is also where to stop the
    # reactor or exit the process. If it raises, the `Resource` fails.
    #
    # A started reactor starts the `Resource` immediately. If the reactor is
    # stopped, or a stop is in progress, the next start starts it.
    #: (?name: (Symbol | String)?, ?retirement_age: untyped, ?on_fault: Proc | Method, ?exclusive: bool) -> Resource
    def create_resource(name: nil, retirement_age: nil, on_fault: Resource::DEFAULT_ON_FAULT, exclusive: false)
      resource = Resource.new(self, @loop, name, retirement_age: retirement_age, on_fault: on_fault, exclusive: exclusive)
      @resources << resource
      begin
        @loop.post { start_created(resource) }.value! if started?
      rescue NotRunningError
        # The loop stopped after the check. The next start starts the `Resource`.
      end
      resource
    end

    #: () -> Array[Resource]
    def resources
      @resources.dup
    end

    # Called on the reactor thread after a `Resource` fails, with the error and
    # the `Resource`. The other `Resource`s continue.
    #: () { (Exception, Resource) -> untyped } -> self
    def on_failure(&block)
      @failure_handlers << block
      self
    end

    #: () -> bool
    def started?
      @loop.running?
    end

    #: () -> bool
    def stopped?
      !started?
    end

    # Counts a start; the first start launches the loop and starts a generation of
    # every `Resource`. With a block, yields and then stops, waiting as `stop` does with
    # its default timeout.
    #
    # Raises WrongThreadError on the reactor thread, and does not count a start.
    # There, a start during a stop would wait for a stop that waits for it.
    #: (?wait: bool) ?{ (Reactor) -> untyped } -> untyped
    def start(wait: true, &block)
      raise WrongThreadError, "#{inspect} cannot start on its own reactor thread. Call start from another thread" if @loop.on_thread?

      @transition.synchronize do
        @starts += 1
        if @starts == 1
          @run += 1
          @loop.start
          result = @loop.post do
            @resources.each(&:start!)
            @resources_started = true
          end
          result.value! if wait
        end
      end
      return self unless block_given?

      begin
        yield self
      ensure
        stop
      end
    end

    # Counts a stop. The stop that balances the last start stops the reactor:
    # every `Resource` stops rotating and retires its current generation, and
    # generations are finished as their claims are released and their queued tasks
    # finish.
    #
    # `timeout` is the number of seconds to wait for that:
    # * `-1` waits until every generation has drained.
    # * `0` finishes every generation immediately, regardless of claims.
    # * A positive number waits that long, then finishes what remains.
    # * `nil` begins stopping and returns without waiting; the loop stops once
    #   every generation has drained.
    #
    # Returns whether every generation drained without being forced (true when
    # starts remain or the reactor was already stopped), or nil when not
    # waiting. Called on the reactor thread, it never waits: it returns nil and
    # stops from another thread.
    #: (?timeout: Numeric?) -> bool?
    def stop(timeout: -1)
      # On the reactor thread, waiting would block the tasks being waited for,
      # so stopping continues on another thread.
      if @loop.on_thread?
        run = @run
        Thread.new { count_stop(timeout, run) }
        return nil
      end

      count_stop(timeout, nil)
    end

    # Waits for a stop that is in progress, or for the reactor thread after a
    # stop, with the same timeouts as `stop`. Returns false if the reactor has
    # starts.
    #: (?timeout: Numeric?) -> bool?
    def wait_for_stop(timeout: -1)
      @transition.synchronize do
        @starts.zero? ? await_stop(timeout) : false
      end
    end

    #: () -> String
    def inspect
      "#<#{self.class.name} #{@name.inspect}>"
    end

    # @!visibility private
    # Called on the reactor thread after a `Resource` fails.
    #: (Exception error, Resource resource) -> void
    def report_failure(error, resource)
      @failure_handlers.each do |handler|
        handler.call(error, resource)
      rescue Exception => e # rubocop:disable Lint/RescueException
        @loop.report_error(e)
      end
    end

    # @!visibility private
    # Called on the reactor thread whenever a generation is finished while
    # stopping.
    #: () -> void
    def check_finished
      return unless @resources.all?(&:finished?)

      @finished.set
      run = @stop_when_finished or return

      @stop_when_finished = nil
      # A start, or a start and a stop, can come before this thread. Then the
      # loop continues. The run is from the stop: a stop with a nil timeout
      # does not wait for begin_stop!, so @finished can still be from that stop
      # when a start and a second stop come before this thread.
      Thread.new do
        @transition.synchronize { @loop.stop(timeout: 0, force: true) if @starts.zero? && @run == run && @finished.set? }
      end
    end

    private

    # Called on the reactor thread. The loop also runs while a stop waits, and
    # then nothing stops a `Resource` that starts. During a start,
    # @resources_started is false, and that start includes the `Resource`. It can
    # also include it before this call, and must not start it twice.
    #: (Resource resource) -> void
    def start_created(resource)
      resource.start! if @resources_started && !resource.running? && !resource.failed?
    end

    # With a run, counts the stop only in that run. A stop from the reactor
    # thread continues on a new thread, and a stop and a start can come before
    # it.
    #: (Numeric? timeout, Integer? run) -> bool?
    def count_stop(timeout, run)
      @transition.synchronize do
        return true if run && run != @run
        return await_stop(timeout) if @starts.zero?

        @starts -= 1
        @starts.zero? ? stop_now(timeout) : true
      end
    end

    #: (Numeric? timeout) -> bool?
    def stop_now(timeout)
      return true unless started?

      # Reset in the same task as begin_stop!. Then a `Resource` that fails or
      # restarts before the task cannot set them early.
      # A failed `Resource` is already stopped, and its begin_stop! does not
      # call check_finished. If all `Resource`s failed, only the last call sets
      # @finished.
      run = @run
      @retiring = @loop.post do
        @resources_started = false
        @finished.reset
        @stop_when_finished = (run if timeout.nil?)
        @resources.each(&:begin_stop!)
        check_finished
      end
      await_stop(timeout)
    end

    # Waits for the stop in progress, or for the reactor thread after a stop. A
    # hook that blocks keeps the thread from ending. Holds @transition.
    #: (Numeric? timeout) -> bool?
    def await_stop(timeout)
      unless started?
        return @loop.finished? if timeout.nil?

        return @loop.join(timeout.negative? ? nil : timeout)
      end
      return nil if timeout.nil?

      deadline = monotonic_now + timeout unless timeout.negative?
      retiring = @retiring
      retiring&.wait(remaining(deadline))
      # @finished is reset in the task of begin_stop!. Until that task is
      # complete, its value is from before the stop.
      finished = (retiring.nil? || retiring.resolved?) && @finished.wait(remaining(deadline))
      @loop.post { @resources.each(&:finish_all!) } unless finished
      @loop.stop(timeout: finished ? remaining(deadline) : @forced_finish_timeout, force: true)
      finished
    end

    #: (Numeric? deadline) -> Numeric?
    def remaining(deadline)
      deadline && [deadline - monotonic_now, 0.0].max
    end

    #: () -> Float
    def monotonic_now
      ::Process.clock_gettime(::Process::CLOCK_MONOTONIC) #: as Float
    end
  end
end
