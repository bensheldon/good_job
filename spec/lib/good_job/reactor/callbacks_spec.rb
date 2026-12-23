# frozen_string_literal: true

require 'rails_helper'

# Calls to `fail!`, `restart`, `start` and `stop` from inside the callbacks of a `Resource`. A callback runs in the
# middle of a step, for example a start. Each example checks that no connection stays open.
RSpec.describe GoodJob::Reactor::Resource do # rubocop:disable RSpec/SpecFilePathFormat
  include ReactorSpecHelpers

  let(:errors) { [] }
  let(:failed) { Concurrent::AtomicBoolean.new(false) }

  # A `Resource` that restarts after each failure.
  def restarting_resource(**options)
    connection_resource = fake_resource(**options)
    connection_resource.on_failure do |error|
      errors << error.message
      connection_resource.restart
    end
    connection_resource
  end

  # Fails the `Resource` the first time only. Returns whether it did.
  def fail_once(connection_resource)
    return false unless failed.make_true

    connection_resource.fail!(RuntimeError.new("from a callback"))
    true
  end

  def fault(connection_resource)
    on_loop { connection_resource.current_generation.fault(RuntimeError.new("fault")) }
  end

  def open_ids
    connections.select(&:open?).map(&:id)
  end

  # Advances past the delays of 5 seconds from on_fault, so that each scheduled start occurs.
  def expect_one_connection_then_none(connection_resource)
    advance(10)

    expect(errors).to eq ["from a callback"]
    expect(open_ids).to eq [on_loop { connection_resource.value.id }]
    expect(reactor.stop(timeout: 2)).to be true
    expect(open_ids).to be_empty
  end

  describe '#fail! with a restart in on_failure' do
    it 'leaves no connection open when called in on_fault' do
      connection_resource = nil
      on_fault = lambda do |_generation, _faults|
        fail_once(connection_resource)
        5
      end
      connection_resource = restarting_resource(on_fault: on_fault)
      reactor.start
      fault(connection_resource)

      expect_one_connection_then_none(connection_resource)
    end

    it 'leaves no connection open when called in around_start' do
      connection_resource = restarting_resource
      connection_resource.around_start do |start, _generation|
        fail_once(connection_resource)
        start.call
      end
      reactor.start

      expect_one_connection_then_none(connection_resource)
    end

    it 'leaves no connection open when called in an around_start that then raises' do
      connection_resource = restarting_resource(on_fault: ->(_generation, _faults) { 5 })
      connection_resource.around_start do |start, _generation|
        raise "start" if fail_once(connection_resource)

        start.call
      end
      reactor.start

      expect_one_connection_then_none(connection_resource)
    end

    it 'leaves no connection open when called in around_start during a rotation' do
      connection_resource = restarting_resource(retirement_age: 300)
      connection_resource.around_start do |start, _generation|
        fail_once(connection_resource) if connections.size == 2
        start.call
      end
      reactor.start
      advance(300)

      expect_one_connection_then_none(connection_resource)
    end

    it 'leaves no connection open when called in around_promotion before the promotion' do
      connection_resource = restarting_resource
      connection_resource.around_promotion do |promotion, _previous_generation, _next_generation|
        fail_once(connection_resource)
        promotion.call
      end
      reactor.start

      expect_one_connection_then_none(connection_resource)
    end

    it 'leaves no connection open when called in around_promotion after the promotion' do
      connection_resource = restarting_resource
      connection_resource.around_promotion do |promotion, _previous_generation, _next_generation|
        promotion.call
        fail_once(connection_resource)
      end
      reactor.start

      expect_one_connection_then_none(connection_resource)
    end

    it 'reports only the first error when called in an around_promotion that then raises' do
      connection_resource = restarting_resource
      connection_resource.around_promotion do |promotion, _previous_generation, _next_generation|
        raise "promotion" if fail_once(connection_resource)

        promotion.call
      end
      reactor.start

      expect_one_connection_then_none(connection_resource)
    end

    it 'leaves no connection open when called in around_finish after a fault' do
      connection_resource = restarting_resource(on_fault: ->(_generation, _faults) { 5 })
      connection_resource.around_finish do |finish, _generation|
        fail_once(connection_resource)
        finish.call
      end
      reactor.start
      fault(connection_resource)

      expect_one_connection_then_none(connection_resource)
    end

    it 'leaves no connection open when called in around_finish during an exclusive rotation' do
      connection_resource = restarting_resource(exclusive: true, retirement_age: 300)
      connection_resource.around_finish do |finish, _generation|
        fail_once(connection_resource)
        finish.call
      end
      reactor.start
      advance(300)

      expect_one_connection_then_none(connection_resource)
    end

    it 'leaves no connection open when called in around_task' do
      connection_resource = restarting_resource
      connection_resource.around_task do |task, _generation|
        fail_once(connection_resource)
        task.call
      end
      reactor.start
      connection_resource.post { :task }.wait

      expect_one_connection_then_none(connection_resource)
    end

    it 'leaves no connection open when called in on_failure' do
      connection_resource = restarting_resource
      connection_resource.on_failure { connection_resource.fail!(RuntimeError.new("again")) if errors.one? }
      reactor.start
      connection_resource.fail!(RuntimeError.new("from a callback"))
      settle

      expect(errors).to eq ["from a callback", "again"]
      expect(open_ids).to eq [3]
      expect(reactor.stop(timeout: 2)).to be true
      expect(open_ids).to be_empty
    end
  end

  it 'leaves no connection open when around_start fails the Resource without a restart' do
    connection_resource = fake_resource
    connection_resource.around_start do |start, _generation|
      connection_resource.fail!(RuntimeError.new("failure"))
      start.call
    end
    reactor.start

    expect(connection_resource).to be_failed
    expect(connection_resource.current_generation).to be_nil
    expect(open_ids).to be_empty
    expect(reactor.stop(timeout: 2)).to be true
  end

  it 'can fail and restart in the same callback' do
    connection_resource = fake_resource
    connection_resource.around_start do |start, _generation|
      if connections.one?
        connection_resource.fail!(RuntimeError.new("failure"))
        # A read of the Result here must not wait for the callback.
        log << [:resolved, connection_resource.restart.resolved?]
      end
      start.call
    end
    reactor.start

    expect(log).to include [:resolved, true]
    expect(open_ids).to eq [2]
    expect(reactor.stop(timeout: 2)).to be true
    expect(open_ids).to be_empty
  end

  it 'skips a waiting task when a callback fails the Resource' do
    connection_resource = fake_resource(on_fault: ->(_generation, _faults) { 5 })
    connection_resource.around_promotion do |promotion, _previous_generation, _next_generation|
      connection_resource.fail!(RuntimeError.new("failure")) if connections.size == 2
      promotion.call
    end
    reactor.start
    fault(connection_resource)
    settle
    result = connection_resource.post { :task }
    advance(5)

    expect(result).to be_skipped
    expect(open_ids).to be_empty
  end

  it 'finishes a generation once when around_finish posts a task to it' do
    connection_resource = fake_resource(retirement_age: 300)
    finishes = 0
    connection_resource.around_finish do |finish, generation|
      finishes += 1
      generation.post { :task } if finishes < 5
      finish.call
    end
    reactor.start
    advance(300)

    expect(finishes).to eq 1
  end

  # `stop` continues on another thread, so it takes effect after the callback.
  %i[around_start around_promotion around_finish].each do |hook|
    it "leaves no connection open when #{hook} stops the reactor and fails the Resource" do
      connection_resource = restarting_resource
      connection_resource.public_send(hook) do |inner, *_args|
        reactor.stop if fail_once(connection_resource)
        inner.call
      end
      reactor.start
      fault(connection_resource) if hook == :around_finish

      wait_until do
        expect(reactor).to be_stopped
        expect(reactor.loop).to be_finished
      end
      expect(open_ids).to be_empty
    end
  end

  it 'leaves no connection open when around_promotion starts the reactor during a stop' do
    connection_resource = fake_resource
    connection_resource.around_promotion do |promotion, _previous_generation, next_generation|
      reactor.start if next_generation.nil? && connections.one?
      promotion.call
    end
    reactor.start
    reactor.stop(timeout: nil)
    settle

    expect(open_ids).to eq [2]
    expect(reactor.stop(timeout: 2)).to be true
    expect(open_ids).to be_empty
  end
end
