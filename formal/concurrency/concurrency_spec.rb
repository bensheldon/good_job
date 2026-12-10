# typed: ignore
# frozen_string_literal: true

# How GoodJob should keep concurrency limits, on the real code. See formal/README.md.
# The specification is the .tla file beside this one.
# Not part of the suite: bin/formal replay

require_relative "../gap_helper"

RSpec.describe "Concurrency limits" do # rubocop:disable RSpec/DescribeClass
  before do
    ActiveJob::Base.queue_adapter = GoodJob::Adapter.new(execution_mode: :external)
    stub_const "LimitedJob", (Class.new(ActiveJob::Base) do
      include GoodJob::ActiveJobExtensions::Concurrency

      good_job_concurrency_rule(label: "only-one", apply_label: true, total_limit: 1)
      define_method(:perform) { nil }
    end)
  end

  it "refuses a second job over total_limit" do
    expect(LimitedJob.perform_later).to be_truthy
    expect(LimitedJob.perform_later).to be false
  end

  # TotalLimitKept. Both jobs pass the enqueue check before either is inserted.
  it "refuses a second job that is enqueued at the same moment", gap: "enqueue-limit-race" do
    nested = false
    allow(GoodJob::Job).to receive(:enqueue).and_wrap_original do |original, *args, **kwargs|
      unless nested
        nested = true
        Thread.new { Rails.application.executor.wrap { LimitedJob.perform_later } }.join
      end
      original.call(*args, **kwargs)
    end
    LimitedJob.perform_later

    expect(GoodJob::Job.where(finished_at: nil).count).to eq 1
  end
end
