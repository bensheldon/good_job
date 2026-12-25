# frozen_string_literal: true

# Helpers for the GoodJob::Reactor specs (ported from PebbleBed's test_helper).
# Include with `include ReactorSpecHelpers` in a reactor spec.
module ReactorSpecHelpers
  # Pops from the queue, waiting up to `seconds`; returns nil on timeout. Queue#pop(timeout:) needs Ruby 3.2, and
  # concurrent-ruby's TimeoutQueue backport needs a newer concurrent-ruby than Rails 6.1 allows.
  def self.pop_within(queue, seconds = 2)
    deadline = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC) + seconds
    loop do
      return queue.pop(true)
    rescue ThreadError
      return nil if ::Process.clock_gettime(::Process::CLOCK_MONOTONIC) > deadline

      sleep 0.01
    end
  end

  # A clock that only moves when advanced, waking any loop reading it.
  class ManualClock
    def initialize
      @now = 0.0
      @listeners = []
    end

    attr_reader :now

    def on_advance(&block)
      @listeners << block
    end

    def advance(seconds)
      @now += seconds
      @listeners.each(&:call)
    end
  end

  # A stand-in resource: a numbered connection that can hold locks only
  # while open, and exposes a pipe so tests can make it readable.
  class FakeConnection
    attr_reader :id, :locks, :reader, :writer

    def initialize(id)
      @id = id
      @open = true
      @locks = []
      @reader, @writer = IO.pipe
    end

    def open?
      @open
    end

    def close
      @open = false
      @locks.clear
      @reader.close
      @writer.close
    end

    def lock(key)
      raise IOError, "connection #{@id} is closed" unless open?

      @locks << key
    end

    def unlock(key)
      raise IOError, "connection #{@id} is closed" unless open?

      @locks.delete(key)
    end
  end

  def self.included(base)
    base.class_eval do
      let(:clock) { ManualClock.new }
      let(:reactor) { GoodJob::Reactor.new(name: "test", clock: clock) }
      let(:log) { [] }
      let(:connections) { [] }

      after do
        reactor.stop(timeout: 0) while reactor.started?
      end
    end
  end

  # A `Resource` whose generations are FakeConnections, logging each lifecycle
  # event as [event, connection id(s)].
  def fake_resource(name: :connection, **options)
    connection_resource = reactor.create_resource(name: name, **options)
    connection_resource.around_start do |start, generation|
      connection = FakeConnection.new(connections.size + 1)
      connections << connection
      generation.value = connection
      log << [:start, connection.id]
      start.call
    end
    connection_resource.around_promotion do |promotion, old_gen, new_gen|
      log << [:promotion, old_gen&.value&.id, new_gen&.value&.id]
      promotion.call
    end
    connection_resource.around_finish do |finish, generation|
      finish.call
    ensure
      log << [:finish, generation.value&.id]
      generation.value&.close
    end
    connection_resource
  end

  # Runs due timers and everything queued on the loop, repeatedly, so a task that
  # schedules more tasks also completes.
  def settle(times = 5)
    times.times do
      reactor.loop.post { reactor.loop.send(:run_due_timers) }.value!
    end
  end

  # Settles first, so that a task deferred before the call, for example the
  # handling of a fault, schedules its timers from the time before the advance.
  def advance(seconds)
    settle
    clock.advance(seconds)
    settle
  end

  def on_loop(&block)
    reactor.loop.post(&block).value!
  end
end
