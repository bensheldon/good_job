# frozen_string_literal: true

require 'rails_helper'

RSpec.describe GoodJob::Reactor::Claim do # rubocop:disable RSpec/SpecFilePathFormat
  include ReactorSpecHelpers

  it 'keeps a retired generation from being finished' do
    connection_resource = fake_resource(retirement_age: 60)
    reactor.start
    claim = on_loop { connection_resource.claim }
    log.clear
    advance(60)

    expect(log).to eq [[:start, 2], [:promotion, 1, 2]]
    on_loop do
      expect(claim.generation.state).to eq :retiring
      expect(connection_resource.retiring_generations).to eq [claim.generation]
    end

    claim.release
    settle
    expect(log).to eq [[:start, 2], [:promotion, 1, 2], [:finish, 1]]
  end

  it 'keeps locks taken with a claim through rotation until unlocked' do
    connection_resource = fake_resource(retirement_age: 60)
    reactor.start
    claim = connection_resource.post do |r|
      r.value.lock(:job_1)
      r.claim
    end.value!
    advance(60)

    expect(connections.first.locks).to eq [:job_1]
    unlocked = claim.post { |generation| generation.value.unlock(:job_1) }
    claim.release
    settle

    expect(unlocked).to be_ok
    expect(connections.first).not_to be_open
  end

  it 'runs claim.post on the claim generation, not the current one' do
    connection_resource = fake_resource(retirement_age: 60)
    reactor.start
    claim = on_loop { connection_resource.claim }
    advance(60)

    expect(claim.post { |generation| generation.value.id }.value!).to eq 1
    expect(connection_resource.post { |r| r.value.id }.value!).to eq 2
  ensure
    claim&.release
  end

  it 'still runs a task posted before release' do
    connection_resource = fake_resource(retirement_age: 60)
    reactor.start
    claim = on_loop { connection_resource.claim }
    advance(60)

    result = nil
    on_loop do
      result = claim.post { |generation| generation.value.id }
      claim.release
    end
    settle

    expect(result.value!).to eq 1
  end

  it 'raises when posting through a released claim' do
    connection_resource = fake_resource
    reactor.start
    claim = on_loop { connection_resource.claim }
    claim.release
    claim.release

    expect(claim).to be_released
    expect { claim.post { :never } }.to raise_error(GoodJob::Reactor::ClaimReleasedError)
  end

  it 'releases the claim in block form' do
    connection_resource = fake_resource
    reactor.start
    generation = on_loop do
      connection_resource.claim { |claim| expect(claim.generation.claims_count).to eq 1 }
      connection_resource.current_generation
    end

    expect(generation.claims_count).to eq 0
  end

  it 'skips a pinned task on a finished generation' do
    connection_resource = fake_resource(retirement_age: 60)
    reactor.start
    generation = on_loop { connection_resource.current_generation }
    advance(60)

    result = generation.post { :never }
    expect(result).to be_skipped
    expect { result.value! }.to raise_error(GoodJob::Reactor::SkippedError)
  end

  it 'makes an exclusive Resource wait for claims before starting' do
    connection_resource = fake_resource(retirement_age: 60, exclusive: true)
    reactor.start
    claim = on_loop { connection_resource.claim }
    log.clear
    advance(60)

    expect(log).to be_empty
    pending = connection_resource.post { |r| r.value.id }
    settle
    expect(pending).not_to be_resolved
    expect { on_loop { claim.generation.claim } }.to raise_error(GoodJob::Reactor::ClaimRefusedError)

    claim.release
    settle
    expect(log).to eq [[:finish, 1], [:start, 2], [:promotion, 1, 2]]
    expect(pending.value!).to eq 2
  end

  it 'finishes claimed generations when stopping with a zero timeout' do
    connection_resource = fake_resource(retirement_age: 60)
    reactor.start
    on_loop { connection_resource.claim }
    advance(60)
    reactor.stop(timeout: 0)

    expect(connections.none?(&:open?)).to be true
  end
end
