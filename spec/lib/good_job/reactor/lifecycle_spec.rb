# frozen_string_literal: true

require 'rails_helper'

RSpec.describe GoodJob::Reactor do # rubocop:disable RSpec/SpecFilePathFormat
  include ReactorSpecHelpers

  it 'starts and promotes a generation on start' do
    connection_resource = fake_resource
    reactor.start

    expect(log).to eq [[:start, 1], [:promotion, nil, 1]]
    on_loop do
      expect(connection_resource.current_generation.state).to eq :current
      expect(connection_resource.value.id).to eq 1
    end
  end

  it 'promotes nothing and finishes the current generation on stop' do
    fake_resource
    reactor.start
    log.clear
    reactor.stop

    expect(log).to eq [[:promotion, 1, nil], [:finish, 1]]
    expect(reactor).not_to be_started
  end

  it 'rotates by starting, then promoting, then finishing' do
    connection_resource = fake_resource(retirement_age: 60)
    reactor.start
    log.clear
    advance(60)

    expect(log).to eq [[:start, 2], [:promotion, 1, 2], [:finish, 1]]
    on_loop { expect(connection_resource.value.id).to eq 2 }
  end

  it 'continues rotating at each retirement age' do
    fake_resource(retirement_age: 60)
    reactor.start
    advance(60)
    advance(60)

    expect(connections.map(&:id)).to eq [1, 2, 3]
    expect(connections.map { |connection| !connection.open? }).to eq [true, true, false]
  end

  it 'finishes before starting in an exclusive rotation' do
    fake_resource(retirement_age: 60, exclusive: true)
    reactor.start
    log.clear
    advance(60)

    expect(log).to eq [[:finish, 1], [:start, 2], [:promotion, 1, 2]]
  end

  it 'never has two open resources for an exclusive Resource' do
    fake_resource(retirement_age: 60, exclusive: true)
    max_open = 0
    reactor.start
    3.times do
      advance(60)
      max_open = [max_open, connections.count(&:open?)].max
    end

    expect(max_open).to eq 1
  end

  it 'finishes on fault, then starts after the delay from on_fault' do
    connection_resource = fake_resource(on_fault: ->(*_args) { 5 })
    reactor.start
    log.clear
    on_loop { connection_resource.current_generation.fault(IOError.new("connection lost")) }
    settle

    expect(log).to eq [[:finish, 1]]
    on_loop { expect(connection_resource.current_generation).to be_nil }

    advance(5)
    expect(log).to eq [[:finish, 1], [:start, 2], [:promotion, 1, 2]]
  end

  it 'passes the faulted generation to promotion as not active' do
    connection_resource = fake_resource(on_fault: ->(*_args) { 5 })
    old_gens = []
    connection_resource.around_promotion do |promotion, old_gen, _new_gen|
      old_gens << old_gen
      promotion.call
    end
    reactor.start
    on_loop { connection_resource.current_generation.fault(IOError.new("connection lost")) }
    advance(5)

    faulted = old_gens.last
    expect(faulted).to be_fault
    expect(faulted).not_to be_active
    expect(faulted.fault_error.message).to eq "connection lost"
  end

  it 'treats a failed start as a fault and retries after the delay from on_fault' do
    connection_resource = fake_resource(on_fault: ->(*_args) { 5 })
    attempts = 0
    connection_resource.around_start do |start, _generation|
      attempts += 1
      raise IOError, "database is down" if attempts < 3

      start.call
    end
    reactor.start

    expect(log).to eq [[:start, 1], [:finish, 1]]
    advance(5)
    expect(attempts).to eq 2
    advance(5)
    expect(attempts).to eq 3
    on_loop { expect(connection_resource.value.id).to eq 3 }
  end

  describe 'a fault after a failed rotation' do
    # A `Resource` whose rotation at 60 seconds fails. Its old generation then has a fault before the retry.
    def fault_after_a_failed_rotation(on_fault:)
      connection_resource = fake_resource(retirement_age: 60, on_fault: on_fault)
      attempts = 0
      connection_resource.around_start do |start, _generation|
        attempts += 1
        raise IOError, "database is down" if attempts == 2

        start.call
      end
      reactor.start
      advance(60)
      on_loop { connection_resource.current_generation.fault(IOError.new("connection lost")) }
      settle
    end

    it 'replaces the retry of the failed rotation' do
      fault_after_a_failed_rotation(on_fault: ->(_generation, faults) { faults * 5 })
      advance(5)
      open_after_first_delay = connections.select(&:open?).map(&:id)
      advance(5)

      expect(connections.select(&:open?).map(&:id)).to eq [3]
      expect(open_after_first_delay).to be_empty
      expect(reactor.stop).to be true
      expect(connections.select(&:open?)).to be_empty
    end

    it 'cancels the retry of the failed rotation when on_fault returns nil' do
      fault_after_a_failed_rotation(on_fault: ->(_generation, faults) { 5 if faults == 1 })
      advance(60)

      expect(connections.select(&:open?)).to be_empty
    end
  end

  it 'cancels a retry that is due in the same pass as a failure and restart' do
    connection_resource = fake_resource(on_fault: ->(*_args) { 5 })
    attempts = 0
    connection_resource.around_start do |start, _generation|
      attempts += 1
      raise IOError, "database is down" if attempts == 1

      start.call
    end
    connection_resource.on_failure { connection_resource.restart }
    reactor.start
    reactor.loop.after(4) { connection_resource.fail!(RuntimeError.new("failure")) }
    advance(5)

    expect(connections.select(&:open?).map(&:id)).to eq [2]
    expect(reactor.stop).to be true
    expect(connections.select(&:open?)).to be_empty
  end

  it 'makes an unpinned task wait for a current generation' do
    connection_resource = fake_resource(on_fault: ->(*_args) { 5 })
    reactor.start
    on_loop { connection_resource.current_generation.fault(IOError.new("connection lost")) }
    settle

    result = connection_resource.post { |r| r.value.id }
    settle
    expect(result).not_to be_resolved

    advance(5)
    expect(result.value!).to eq 2
  end

  it 'fails only its Resource on a failed promotion' do
    connection_resource = fake_resource(retirement_age: 60)
    other_resource = fake_resource(name: :other)
    failures = Queue.new
    reactor.on_failure { |error, failed| failures << [error.message, failed] }
    connection_resource.around_promotion do |promotion, old_gen, new_gen|
      raise "could not move the heartbeat" if old_gen && new_gen

      promotion.call
    end
    reactor.start
    advance(60)

    expect(ReactorSpecHelpers.pop_within(failures, 2)).to eq ["could not move the heartbeat", connection_resource]
    expect(reactor).to be_started
    on_loop do
      expect(connection_resource).to be_failed
      expect(connection_resource.current_generation).to be_nil
      expect(other_resource).not_to be_failed
      expect(other_resource.current_generation).to be_active
    end
    expect(connection_resource.post { :never }).to be_skipped
  end

  it 'counts starts' do
    fake_resource
    reactor.start
    reactor.start do
      expect(reactor).to be_started
    end
    expect(reactor).to be_started

    reactor.stop
    expect(reactor).not_to be_started
  end

  it 'starts a stopped reactor again with a new generation' do
    connection_resource = fake_resource
    reactor.start
    reactor.stop
    reactor.start

    on_loop { expect(connection_resource.value.id).to eq 2 }
  end

  it 'treats Resource names as optional labels' do
    unnamed = reactor.create_resource
    first = reactor.create_resource(name: :connection)
    second = reactor.create_resource(name: :connection)

    expect(unnamed.name).to be_nil
    expect(unnamed.inspect).to eq "#<GoodJob::Reactor::Resource>"
    expect(first.inspect).to eq "#<GoodJob::Reactor::Resource :connection>"
    expect(reactor.resources).to eq [unnamed, first, second]
  end

  it 'passes on_fault the faulted generation and the faults in a row' do
    calls = []
    connection_resource = fake_resource(on_fault: lambda { |generation, faults|
      calls << [generation.value&.id, generation.fault_error.message, faults]
      5
    })
    attempts = 0
    connection_resource.around_start do |start, _generation|
      attempts += 1
      raise IOError, "database is down" if attempts.between?(2, 3)

      start.call
    end
    reactor.start
    on_loop { connection_resource.current_generation.fault(IOError.new("connection lost")) }
    3.times { advance(5) }

    expect(calls).to eq [[1, "connection lost", 1], [2, "database is down", 2], [3, "database is down", 3]]
    on_loop { expect(connection_resource.value.id).to eq 4 }

    on_loop { connection_resource.current_generation.fault(IOError.new("connection lost")) }
    settle
    expect(calls.last.last).to eq 1
  end

  it 'defaults on_fault to starting a new generation right away' do
    connection_resource = fake_resource
    reactor.start
    on_loop { connection_resource.current_generation.fault(IOError.new("connection lost")) }
    settle

    on_loop { expect(connection_resource.value.id).to eq 2 }
  end

  it 'can wait longer after each fault, up to a limit' do
    connection_resource = fake_resource(on_fault: ->(_generation, faults) { [faults * 5, 60].min })
    connection_resource.around_start { raise IOError, "database is down" }
    reactor.start

    [5, 10, 15, 20, 25, 30, 35, 40, 45, 50, 55, 60, 60, 60].each do |delay|
      starts = connections.size
      advance(delay - 1)
      expect(connections.size).to eq(starts), "started before #{delay} seconds"

      advance(1)
      expect(connections.size).to eq(starts + 1), "did not start after #{delay} seconds"
    end
  end

  it 'starts no new generation when on_fault returns nil' do
    connection_resource = fake_resource(on_fault: ->(*_args) {})
    reactor.start
    on_loop { connection_resource.current_generation.fault(IOError.new("connection lost")) }
    advance(60)

    expect(connections.size).to eq 1
    on_loop { expect(connection_resource.current_generation).to be_nil }
  end

  it 'lets on_fault stop the reactor' do
    the_reactor = reactor
    connection_resource = fake_resource(on_fault: ->(*_args) { the_reactor.stop })
    reactor.start
    on_loop { connection_resource.current_generation.fault(IOError.new("connection lost")) }
    sleep 0.001 while reactor.started?

    expect(connections.size).to eq 1
    expect(connections.first).not_to be_open
  end

  it 'fails the Resource on an on_fault error' do
    failures = Queue.new
    reactor.on_failure { |error| failures << error }
    connection_resource = fake_resource(on_fault: ->(*_args) { raise "give up" })
    reactor.start
    on_loop { connection_resource.current_generation.fault(IOError.new("connection lost")) }

    expect(ReactorSpecHelpers.pop_within(failures, 2).message).to eq "give up"
    expect(reactor).to be_started
    expect(on_loop { connection_resource.failed? }).to be true
  end

  it 'accepts anything with to_f as retirement_age' do
    duration = Struct.new(:seconds) { delegate :to_f, to: :seconds }.new(60)
    connection_resource = fake_resource(retirement_age: duration)
    reactor.start
    advance(60)

    expect(connection_resource.retirement_age).to eq 60.0
    on_loop { expect(connection_resource.value.id).to eq 2 }
  end
end
