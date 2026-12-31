# frozen_string_literal: true

require 'rails_helper'

# An exclusive `Resource` has at most one open generation, also when the reactor
# starts again before the old generation closes.
RSpec.describe GoodJob::Reactor::Resource do # rubocop:disable RSpec/SpecFilePathFormat
  include ReactorSpecHelpers

  # The number of open generations at the start of each one.
  let(:open_counts) { [] }

  def exclusive_resource(**options)
    open = 0
    counts = open_counts
    connection_resource = fake_resource(exclusive: true, **options)
    connection_resource.around_start do |start, _generation|
      open += 1
      counts << open
      start.call
    end
    connection_resource.around_finish do |finish, _generation|
      finish.call
    ensure
      open -= 1
    end
    connection_resource
  end

  # Starts the reactor again while a claim keeps the first generation open.
  def start_during_a_stop(connection_resource)
    reactor.start
    claim = on_loop { connection_resource.claim }
    reactor.stop(timeout: nil)
    reactor.start
    claim
  end

  it 'waits for the old generation to finish when started during a stop' do
    connection_resource = exclusive_resource
    claim = start_during_a_stop(connection_resource)
    waiting = connection_resource.post { |resource| resource.value.id }
    settle

    expect(connections.size).to eq 1
    expect(on_loop { connection_resource.current_generation }).to be_nil
    expect(waiting).not_to be_resolved
    expect(claim.post { |generation| generation.value.id }.value!).to eq 1

    claim.release

    expect(waiting.value!).to eq 2
    expect(log).to eq [
      [:start, 1], [:promotion, nil, 1], [:promotion, 1, nil],
      [:finish, 1], [:start, 2], [:promotion, nil, 2]
    ]
    expect(open_counts.max).to eq 1
  end

  it 'rotates after the promotion of a start that waited' do
    claim = start_during_a_stop(exclusive_resource(retirement_age: 60))
    advance(60)
    expect(connections.size).to eq 1

    claim.release
    advance(60)

    expect(connections.map(&:open?)).to eq [false, false, true]
    expect(open_counts.max).to eq 1
  end

  it 'waits for the old generation in a stop while a start waits' do
    connection_resource = exclusive_resource
    the_reactor = reactor
    claim = start_during_a_stop(connection_resource)
    waiting = connection_resource.post { :never }
    stopper = Thread.new { the_reactor.stop }
    sleep 0.001 until on_loop { !connection_resource.running? }

    claim.release

    expect(stopper.value).to be true
    expect(waiting).to be_skipped
    expect(reactor).to be_stopped
    expect(connections.map(&:open?)).to eq [false]
  end

  it 'finishes the old generation at the timeout of a stop while a start waits' do
    connection_resource = exclusive_resource
    [0, 0.05].each do |timeout|
      connections.clear
      start_during_a_stop(connection_resource)

      expect(reactor.stop(timeout: timeout)).to be false
      expect(reactor).to be_stopped
      expect(connections.map(&:open?)).to eq [false]
    end
  end

  it 'can stop and start a second time while a start waits' do
    claim = start_during_a_stop(exclusive_resource)

    expect(reactor.stop(timeout: nil)).to be_nil
    reactor.start
    settle
    expect(connections.size).to eq 1

    claim.release
    settle

    expect(connections.map(&:open?)).to eq [false, true]
    expect(open_counts.max).to eq 1
    expect(reactor.stop).to be true
  end

  it 'uses the delay from on_fault when the old generation faults while a start waits' do
    connection_resource = exclusive_resource(on_fault: ->(_generation, _faults) { 5 })
    claim = start_during_a_stop(connection_resource)
    claim.generation.fault(IOError.new("connection lost"))
    settle
    expect(connections.map(&:open?)).to eq [false]

    advance(5)

    expect(connections.map(&:open?)).to eq [false, true]
    expect(log.last).to eq [:promotion, nil, 2]
    expect(open_counts.max).to eq 1
  end

  it 'can fail and restart while a start waits' do
    connection_resource = exclusive_resource
    start_during_a_stop(connection_resource)
    connection_resource.fail!(RuntimeError.new("failure"))
    connection_resource.restart.value!

    expect(connections.map(&:open?)).to eq [false, true]
    expect(open_counts.max).to eq 1
  end

  it 'waits for the old generation when a stop and a start come during a rotation' do
    connection_resource = exclusive_resource(retirement_age: 60)
    reactor.start
    claim = on_loop { connection_resource.claim }
    advance(60)
    reactor.stop(timeout: nil)
    reactor.start
    settle
    expect(connections.size).to eq 1

    claim.release
    settle

    expect(connections.map(&:open?)).to eq [false, true]
    expect(open_counts.max).to eq 1
  end

  context 'when a finish hook blocks' do
    let(:reactor) { GoodJob::Reactor.new(name: "test", clock: clock, forced_finish_timeout: 0.01) }

    # The stop returns before the hook does. The start waits for the reactor thread.
    it 'waits for the hook in the next start' do
      release = Queue.new
      the_reactor = reactor
      exclusive_resource.around_finish do |finish, _generation|
        release.pop
        finish.call
      end
      reactor.start

      expect(reactor.stop(timeout: 0)).to be false
      starter = Thread.new { the_reactor.start }
      expect(starter.join(0.05)).to be_nil
      expect(connections.size).to eq 1

      release.close
      starter.join

      expect(connections.map(&:open?)).to eq [false, true]
      expect(open_counts.max).to eq 1
    ensure
      release.close
    end
  end

  it 'is started by the next start when created during a stop' do
    other = fake_resource(name: :other)
    reactor.start
    claim = on_loop { other.claim }
    reactor.stop(timeout: nil)
    connection_resource = reactor.create_resource(name: :connection, exclusive: true)
    expect(on_loop { connection_resource.current_generation }).to be_nil

    reactor.start

    expect(on_loop { connection_resource.current_generation.state }).to eq :current
    claim.release
  end

  it 'does not wait for the old generation without exclusive' do
    connection_resource = fake_resource
    claim = start_during_a_stop(connection_resource)

    expect(connections.map(&:open?)).to eq [true, true]
    expect(connection_resource.post { |resource| resource.value.id }.value!).to eq 2
    claim.release
    settle

    expect(connections.map(&:open?)).to eq [false, true]
  end
end
