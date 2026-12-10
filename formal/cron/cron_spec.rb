# typed: ignore
# frozen_string_literal: true

# How GoodJob should enqueue cron jobs, on the real code. See formal/README.md.
# The specification is the .tla file beside this one.
# Not part of the suite: bin/formal replay

require_relative "../gap_helper"

RSpec.describe "Cron" do
  let(:entry) { GoodJob::CronEntry.new(key: "example", cron: "* * * * *", class: "CronJob") }
  let(:cron_at) { Time.current.at_beginning_of_minute }

  before do
    ActiveJob::Base.queue_adapter = GoodJob::Adapter.new(execution_mode: :external)
    stub_const "PERFORMED", []
    stub_const "CronJob", Class.new(ActiveJob::Base) { define_method(:perform) { PERFORMED << :ran } }
  end

  # OnePerTime
  it "enqueues one job for a time when two processes try" do
    entry.enqueue(cron_at)
    entry.enqueue(cron_at)

    expect(GoodJob::Job.count).to eq 1
  end

  # OnePerTime. The job ran, cleanup deleted it, and then a process fired late or restarted within its grace period.
  it "enqueues one job for a time after cleanup has deleted the first", gap: "cron-duplicate-after-cleanup" do
    entry.enqueue(cron_at)
    GoodJob.perform_inline
    GoodJob.cleanup_preserved_jobs(older_than: 0)

    entry.enqueue(cron_at)
    GoodJob.perform_inline

    expect(PERFORMED).to eq [:ran]
  end
end
