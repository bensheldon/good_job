# frozen_string_literal: true

require 'rails_helper'

RSpec.describe GoodJob::Reactor::Loop do
  let(:clock) { ReactorSpecHelpers::ManualClock.new }
  let!(:reactor_loop) { described_class.new(name: "loop_test", clock: clock).start }

  after do
    reactor_loop.stop(force: true)
  end

  it 'runs posts on the loop thread and returns a result' do
    result = reactor_loop.post { Thread.current.name }

    expect(result.value!).to eq "loop_test"
    expect(result).to be_ok
  end

  it 'captures errors in the result' do
    result = reactor_loop.post { raise ArgumentError, "boom" }

    expect(result).to be_failed
    expect(result.error).to be_an_instance_of ArgumentError
    expect { result.value! }.to raise_error(ArgumentError)
  end

  it 'runs posts from the loop thread immediately' do
    inner_resolved = reactor_loop.post { reactor_loop.post { :inner }.resolved? }.value!

    expect(inner_resolved).to be true
  end

  it 'calls back a watcher when the io is readable' do
    reader, writer = IO.pipe
    seen = Queue.new
    reactor_loop.watch(reader) { seen << reader.read_nonblock(10) }
    writer.write("hi")

    expect(ReactorSpecHelpers.pop_within(seen, 2)).to eq "hi"
  ensure
    reader&.close
    writer&.close
  end

  it 'fires timers following the clock' do
    fired = Queue.new
    reactor_loop.after(5) { fired << :after }
    reactor_loop.every(2) { fired << :every }

    clock.advance(2)
    expect(ReactorSpecHelpers.pop_within(fired, 2)).to eq :every
    clock.advance(3)
    expect([ReactorSpecHelpers.pop_within(fired, 2), ReactorSpecHelpers.pop_within(fired, 2)].sort).to eq [:after, :every].sort
  end

  it 'varies each interval by up to the jitter' do
    # Kernel.rand of 0.75 lengthens each interval by half the jitter: 10 * (1 + (0.2 * 0.5)) = 11
    allow(Kernel).to receive(:rand).and_return(0.75)
    fired = Queue.new
    reactor_loop.every(10, jitter: 0.2) { fired << clock.now }

    clock.advance(10.9)
    expect(ReactorSpecHelpers.pop_within(fired, 0.2)).to be_nil
    clock.advance(0.1)
    expect(ReactorSpecHelpers.pop_within(fired, 2)).to eq 11.0
    clock.advance(10.9)
    expect(ReactorSpecHelpers.pop_within(fired, 0.2)).to be_nil
    clock.advance(0.1)
    expect(ReactorSpecHelpers.pop_within(fired, 2)).to be_within(0.001).of(22.0)
  end

  it 'does not fire canceled timers' do
    fired = []
    timer = reactor_loop.after(1) { fired << :fired }
    timer.cancel
    clock.advance(2)
    reactor_loop.post { reactor_loop.send(:run_due_timers) }.value!

    expect(fired).to be_empty
  end

  it 'does not fire a timer canceled by an earlier timer in the same pass' do
    fired = []
    later = [reactor_loop.after(2) { fired << :after }, reactor_loop.every(2) { fired << :every }]
    reactor_loop.after(1) { later.each(&:cancel) }
    # Wait until the loop has every timer. It runs due timers before its queue.
    reactor_loop.post { nil }.value!
    clock.advance(2)
    reactor_loop.post { reactor_loop.send(:run_due_timers) }.value!

    expect(fired).to be_empty
  end

  it 'sends watcher and timer errors to on_error' do
    errors = Queue.new
    reactor_loop.on_error { |error| errors << error }
    reactor_loop.after(1) { raise "timer failed" }
    clock.advance(1)

    expect(ReactorSpecHelpers.pop_within(errors, 2).message).to eq "timer failed"
  end

  it 'warns about an error in on_error, and continues' do
    errors = Queue.new
    reactor_loop.on_error { raise NotImplementedError, "handler failed" }
    reactor_loop.on_error { |error| errors << error }
    reported = nil

    expect do
      reactor_loop.after(1) { raise "timer failed" }
      clock.advance(1)
      # Wait for the timer. The loop can run a posted task before it.
      reported = ReactorSpecHelpers.pop_within(errors, 2)
    end.to output(/NotImplementedError: handler failed.*RuntimeError: timer failed/).to_stderr

    expect(reported&.message).to eq "timer failed"
    expect(reactor_loop.post { :ran }.wait(2)).to be_truthy
  end

  it 'does not rescue an exit or a signal in on_error' do
    [SystemExit, Interrupt].each do |exit_class|
      other_loop = described_class.new
      other_loop.on_error { raise exit_class, "exit" }

      expect { other_loop.report_error(RuntimeError.new("failed")) }.to raise_error(exit_class)
    end
  end

  it 'counts starts' do
    reactor_loop.start
    expect(reactor_loop.stop).to be_truthy
    expect(reactor_loop).to be_running

    reactor_loop.stop
    expect(reactor_loop).not_to be_running
  end

  it 'raises when posting while stopped' do
    reactor_loop.stop

    expect { reactor_loop.post { :never } }.to raise_error(GoodJob::Reactor::NotRunningError)
  end
end
