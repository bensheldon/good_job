# typed: ignore
# frozen_string_literal: true

# How GoodJob should start a scheduler, on the real code. See formal/README.md.
# The specification is the .tla file beside this one.
# Not part of the suite: bin/formal replay

require_relative "../gap_helper"

RSpec.describe "A scheduler" do # rubocop:disable RSpec/DescribeClass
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
end
