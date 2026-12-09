# typed: ignore
# frozen_string_literal: true

# Replays on the real code the traces in which today's design breaks a promise of IDEAL.md.
# Not part of the suite: bundle exec rspec formal/order/order_spec.rb

require_relative "../../spec/rails_helper"

RSpec.describe "Order model findings" do # rubocop:disable RSpec/DescribeClass
  before do
    ActiveJob::Base.queue_adapter = GoodJob::Adapter.new(execution_mode: :external)
    stub_const "PERFORMED", []
    stub_const "NamedJob", Class.new(ActiveJob::Base) { define_method(:perform) { |name| PERFORMED << name } }
  end

  # sort_by_created_at, TakesFirst: two jobs of one priority are due; the one scheduled later is taken first
  it "takes the job that was created first, not the one that was scheduled first" do
    # The default of GoodJob::Configuration#dequeue_query_sort. The demo app that the specs run in sets :scheduled_at.
    allow(GoodJob.configuration).to receive(:dequeue_query_sort).and_return(:created_at)

    NamedJob.set(wait: 10.seconds).perform_later("created first, scheduled second")
    NamedJob.perform_later("created second, scheduled first")

    Timecop.travel(1.minute.from_now) { GoodJob.perform_inline }

    expect(PERFORMED).to eq ["created first, scheduled second", "created second, scheduled first"]
  end
end
