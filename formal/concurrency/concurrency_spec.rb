# typed: ignore
# frozen_string_literal: true

# Replays on the real code the traces in which today's design breaks a promise of IDEAL.md.
# Not part of the suite: bundle exec rspec formal/concurrency/concurrency_spec.rb

require_relative "../../spec/rails_helper"

RSpec.describe "Concurrency model findings" do # rubocop:disable RSpec/DescribeClass
  before do
    ActiveJob::Base.queue_adapter = GoodJob::Adapter.new(execution_mode: :external)
    stub_const "LimitedJob", (Class.new(ActiveJob::Base) do
      include GoodJob::ActiveJobExtensions::Concurrency

      good_job_concurrency_rule(label: "only-one", apply_label: true, total_limit: 1)
      define_method(:perform) { nil }
    end)
  end

  # today, TotalLimitKept: EnqueueCheck(j1), EnqueueCheck(j2), EnqueueInsert(j1), EnqueueInsert(j2)
  it "enqueues two jobs over a total_limit of one when both are checked before either is inserted" do
    expect(LimitedJob.perform_later).to be_truthy
    expect(LimitedJob.perform_later).to be false
    GoodJob::Job.delete_all

    # The first enqueue has passed its check and is about to insert when the second one runs.
    second = nil
    nested = false
    allow(GoodJob::Job).to receive(:enqueue).and_wrap_original do |original, *args, **kwargs|
      unless nested
        nested = true
        second = Thread.new { Rails.application.executor.wrap { LimitedJob.perform_later } }.value
      end
      original.call(*args, **kwargs)
    end
    first = LimitedJob.perform_later

    expect([first, second]).to all(be_truthy)
    expect(GoodJob::Job.where(finished_at: nil).count).to eq 2
  end
end
