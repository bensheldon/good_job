# typed: ignore
# frozen_string_literal: true

# The order in which GoodJob should take jobs, on the real code. See formal/README.md.
# The specification is the .tla file beside this one.
# Not part of the suite: bin/formal replay

require_relative "../gap_helper"

RSpec.describe "Order" do
  before do
    ActiveJob::Base.queue_adapter = GoodJob::Adapter.new(execution_mode: :external)
    stub_const "PERFORMED", []
    stub_const "NamedJob", Class.new(ActiveJob::Base) { define_method(:perform) { |name| PERFORMED << name } }
  end

  # TakesFirst. With GoodJob's own default for dequeue_query_sort.
  it "takes the job that was scheduled first, among jobs of one priority", gap: "default-order-is-created-at" do
    # The demo app that the specs run in sets :scheduled_at. GoodJob's default is :created_at.
    allow(GoodJob.configuration).to receive(:dequeue_query_sort).and_return(:created_at)

    NamedJob.set(wait: 10.seconds).perform_later("scheduled second")
    NamedJob.perform_later("scheduled first")

    Timecop.travel(1.minute.from_now) { GoodJob.perform_inline }

    expect(PERFORMED).to eq ["scheduled first", "scheduled second"]
  end
end
