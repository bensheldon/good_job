# typed: ignore
# frozen_string_literal: true

# How a GoodJob capsule and its schedulers should behave, on the real code. See formal/README.md.
# The specification is the .tla file beside this one.
# Not part of the suite: bin/formal replay

require_relative "../gap_helper"

RSpec.describe "A capsule" do # rubocop:disable RSpec/DescribeClass
  # VisibleIsReady, NoCrash. A job thread registers the process, which reads the stats of every
  # scheduler, at the moment that another scheduler is being started.
  it "cannot be found by other threads before it is ready", gap: "scheduler-visible-before-ready" do
    error = nil
    allow(GoodJob::Scheduler::ThreadPoolExecutor).to receive(:new).and_wrap_original do |original, *args|
      # The scheduler is about to get its thread pool. Another thread reads the stats now.
      Thread.new do
        GoodJob::Process.process_state
      rescue StandardError => e
        error = e
      end.join
      original.call(*args)
    end

    scheduler = GoodJob::Scheduler.new(GoodJob::JobPerformer.new("*"), max_threads: 1)

    expect(error).to be_nil
  ensure
    scheduler&.shutdown
  end

  # NoTaskAfterShutdown. A task waits in the pool's queue because every thread is busy. The
  # scheduler is asked to shut down, and then the busy thread finishes.
  it "starts no task after its scheduler is asked to shut down", gap: "queued-task-runs-after-shutdown" do
    started = Concurrent::AtomicFixnum.new(0)
    release = Concurrent::Event.new
    performer = GoodJob::JobPerformer.new("*")
    allow(performer).to receive(:next) do
      started.increment
      release.wait(10)
      nil
    end

    scheduler = GoodJob::Scheduler.new(performer, max_threads: 1)
    scheduler.send(:create_task) # takes the only thread
    wait_until { expect(started.value).to eq 1 }
    scheduler.send(:create_task) # waits in the queue

    shutdown = Thread.new { scheduler.shutdown(timeout: -1) }
    wait_until { expect(scheduler.send(:executor)).to be_shuttingdown }
    release.set
    shutdown.join(10)

    expect(started.value).to eq 1
  ensure
    release&.set
    scheduler&.shutdown(timeout: 0)
  end
end
