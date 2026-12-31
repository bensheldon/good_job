# frozen_string_literal: true

require 'rails_helper'

# Reactor#create_resource and Resource#every, while the reactor starts or stops.
RSpec.describe GoodJob::Reactor do # rubocop:disable RSpec/SpecFilePathFormat
  include ReactorSpecHelpers

  let(:stoppers) { [] }

  after do
    # A stop that never returns holds the lock that the next stop needs.
    stoppers.each { |stopper| stopper.kill.join }
  end

  # Starts a stop that waits for a claim, and returns the claim.
  def stop_with_a_claim(timeout)
    connection_resource = fake_resource
    the_reactor = reactor
    reactor.start
    claim = connection_resource.post(&:claim).value!
    stoppers << Thread.new { the_reactor.stop(timeout: timeout) }
    sleep 0.001 until on_loop { !connection_resource.running? }
    claim
  end

  # Creates a `Resource` with the block while a stop waits for a claim. Then
  # checks that the stop completes, and that the next start starts the `Resource`.
  def expect_created_during_stop(timeout)
    claim = stop_with_a_claim(timeout)
    created = yield claim

    expect(reactor.resources.last).to equal created
    expect(on_loop { created.current_generation }).to be_nil

    skipped = created.post { raise "ran" }
    skipped.wait
    expect(skipped).to be_skipped

    claim.release

    expect(stoppers.last.join(2)).to be_truthy
    expect(reactor.wait_for_stop(timeout: 2)).to be true
    expect(created.current_generation).to be_nil

    reactor.start

    expect(created.current_generation.state).to eq :current
    expect(reactor.stop).to be true
  end

  # Counts the generations that start from now on.
  def count_starts
    allow(GoodJob::Reactor::Resource::Generation).to receive(:new).and_call_original
  end

  def expect_starts(count)
    expect(GoodJob::Reactor::Resource::Generation).to have_received(:new).exactly(count).times
  end

  describe '#create_resource' do
    { "the default timeout" => -1, "a nil timeout" => nil, "a timeout" => 30 }.each do |label, timeout|
      it "starts nothing on another thread during a stop with #{label}" do
        expect_created_during_stop(timeout) { reactor.create_resource }
      end

      it "starts nothing in a task during a stop with #{label}" do
        expect_created_during_stop(timeout) { |claim| claim.post { reactor.create_resource }.value! }
      end

      it "starts nothing in a hook during a stop with #{label}" do
        created = nil
        other_claim = nil
        other = reactor.create_resource
        other.around_promotion do |promotion, _previous_generation, next_generation|
          promotion.call
          other_claim ||= next_generation.claim
        end
        other.around_finish do |finish, _generation|
          created ||= reactor.create_resource
          finish.call
        end

        expect_created_during_stop(timeout) do
          expect(created).to be_nil
          other_claim.release
          on_loop { created }
        end
      end
    end

    it 'starts nothing during a stop that gets to its timeout' do
      claim = stop_with_a_claim(0.1)
      created = reactor.create_resource

      expect(stoppers.last.value).to be false
      expect(claim.generation).to be_finished
      expect(created.current_generation).to be_nil
      expect(reactor.loop).to be_finished
    end

    it 'is started by a start that cancels a stop' do
      claim = stop_with_a_claim(nil)
      created = reactor.create_resource
      expect(on_loop { created.current_generation }).to be_nil

      reactor.start
      expect(created.current_generation.state).to eq :current

      claim.release
      expect(reactor.stop).to be true
      expect(created.current_generation).to be_nil
    end

    # A second start of the new `Resource` leaves its first generation open.
    { "an exclusive" => true, "an ordinary" => false }.each do |label, exclusive|
      it "has #{label} Resource started once by the next start" do
        claim = stop_with_a_claim(nil)
        count_starts
        created = reactor.create_resource(exclusive: exclusive)
        2.times { reactor.start }
        generation = created.current_generation

        # One generation of each of the two `Resource`s.
        expect_starts(2)
        expect(generation.state).to eq :current

        claim.release
        2.times { expect(reactor.stop).to be true }
        expect(generation).to be_finished
      end
    end

    it 'does not raise when the loop stops between the check and the post' do
      reactor.start
      reactor.stop
      checks = 0
      allow(reactor).to receive(:started?).and_wrap_original do |started|
        checks += 1
        checks == 1 || started.call
      end
      created = reactor.create_resource
      expect(created.current_generation).to be_nil

      reactor.start
      expect(created.current_generation.state).to eq :current
    end

    it 'starts one generation in a hook during a start' do
      created = nil
      reactor.create_resource.around_start do |start, _generation|
        created = reactor.create_resource
        start.call
      end
      count_starts
      reactor.start

      expect_starts(2)
      expect(created.current_generation.state).to eq :current
      expect(reactor.stop).to be true
    end

    # The `Resource` is registered before the start gets to it. Thus the start
    # includes it, and create_resource must not start it again.
    it 'starts one generation on another thread during a start' do
      the_reactor = reactor
      entered = Queue.new
      continue = Queue.new
      reactor.create_resource.around_start do |start, _generation|
        entered << true
        continue.pop
        start.call
      end
      count_starts
      reactor.start(wait: false)
      entered.pop
      creator = Thread.new { the_reactor.create_resource }
      sleep 0.001 until creator.status == "sleep"
      continue << true
      creator.join

      expect_starts(2)
      expect(creator.value.current_generation.state).to eq :current
      expect(reactor.stop).to be true
    end
  end

  describe 'Resource#every' do
    it 'adds one timer at the next start when called during a stop' do
      claim = stop_with_a_claim(nil)
      ticks = 0
      reactor.resources.first.every(10) { ticks += 1 }
      reactor.start
      advance(10)

      expect(ticks).to eq 1
      claim.release
    end

    it 'adds one timer at the restart when called after a failure' do
      connection_resource = fake_resource
      reactor.start
      connection_resource.fail!(IOError.new("failed"))
      ticks = 0
      connection_resource.every(10) { ticks += 1 }
      connection_resource.restart.value!
      advance(10)

      expect(ticks).to eq 1
    end
  end
end
