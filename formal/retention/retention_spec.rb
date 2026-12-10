# typed: ignore
# frozen_string_literal: true

# Replays on the real code the traces in which today's design breaks a promise of IDEAL.md.
# Not part of the suite: bundle exec rspec formal/retention/retention_spec.rb

require_relative "../../spec/rails_helper"

RSpec.describe "Retention model findings" do # rubocop:disable RSpec/DescribeClass
  before do
    ActiveJob::Base.queue_adapter = GoodJob::Adapter.new(execution_mode: :external)
    stub_const "OkJob", Class.new(ActiveJob::Base) { define_method(:perform) { nil } }
    stub_const "DiscardedJob", (Class.new(ActiveJob::Base) do
      discard_on StandardError
      define_method(:perform) { raise "discard me" }
    end)
  end

  def cleanup
    GoodJob.cleanup_preserved_jobs(older_than: 0, include_discarded: true)
  end

  # today, BatchJobsKept: one job finishes and its retention period passes; cleanup runs while the batch is unfinished
  it "deletes a job of a batch that is still unfinished" do
    batch = GoodJob::Batch.enqueue do
      OkJob.set(queue: "first").perform_later
      OkJob.set(queue: "second").perform_later
    end
    GoodJob.perform_inline("first")

    cleanup

    expect(GoodJob::BatchRecord.find(batch.id)).not_to be_finished
    expect(GoodJob::Job.where(batch_id: batch.id).pluck(:queue_name)).to eq ["second"]
  end

  # today, UnfinishedKept: cleanup plucks a finished job, the job is retried, and cleanup deletes it
  it "deletes a job that was retried after cleanup picked it" do
    DiscardedJob.perform_later
    GoodJob.perform_inline
    job = GoodJob::Job.first

    retried = false
    allow(GoodJob::Execution).to receive(:where).and_wrap_original do |original, *args|
      unless retried
        retried = true
        job.retry_job # between the pluck and the two deletes
        expect(job.reload).to have_attributes(finished_at: nil)
      end
      original.call(*args)
    end
    cleanup

    expect(retried).to be true
    expect(GoodJob::Job.count).to eq 0
  end

  # today, BatchOutlivesJobs: the batch finishes, a job is retried, and cleanup deletes the batch
  it "deletes a batch that still has a job" do
    batch = GoodJob::Batch.enqueue { DiscardedJob.perform_later }
    GoodJob.perform_inline
    expect(GoodJob::BatchRecord.find(batch.id)).to be_finished

    GoodJob::Job.first.retry_job
    cleanup

    expect(GoodJob::BatchRecord.where(id: batch.id)).to be_empty
    expect(GoodJob::Job.first).to have_attributes(batch_id: batch.id, finished_at: nil)
  end
end
