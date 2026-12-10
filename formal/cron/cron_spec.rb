# typed: ignore
# frozen_string_literal: true

# Replays on the real code the traces in which today's design breaks a promise of IDEAL.md.
# Not part of the suite: bundle exec rspec formal/cron/cron_spec.rb

require_relative "../../spec/rails_helper"

RSpec.describe "Cron model findings" do # rubocop:disable RSpec/DescribeClass
  before do
    ActiveJob::Base.queue_adapter = GoodJob::Adapter.new(execution_mode: :external)
    stub_const "PERFORMED", []
    stub_const "CronJob", Class.new(ActiveJob::Base) { define_method(:perform) { PERFORMED << :ran } }
  end

  # today_short_retention, OnePerTime: one process enqueues, the job runs, cleanup deletes it, another process fires late
  it "enqueues a second job for a cron time once cleanup has deleted the first" do
    entry = GoodJob::CronEntry.new(key: "example", cron: "* * * * *", class: "CronJob")
    cron_at = Time.current.at_beginning_of_minute

    entry.enqueue(cron_at) # one process, on time
    entry.enqueue(cron_at) # another process: the unique index refuses it
    expect(GoodJob::Job.count).to eq 1
    GoodJob.perform_inline

    GoodJob.cleanup_preserved_jobs(older_than: 0)
    entry.enqueue(cron_at) # a process that is late, or that restarted within its grace period
    GoodJob.perform_inline

    expect(PERFORMED).to eq [:ran, :ran]
  end
end
