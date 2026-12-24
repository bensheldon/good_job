# typed: ignore
# frozen_string_literal: true

# What cleanup should delete, on the real code. See formal/README.md.
# The specification is the .tla file beside this one.
# Not part of the suite: bin/formal replay

require_relative "../gap_helper"

RSpec.describe "Cleanup" do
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

  # BatchJobsKept
  it "keeps a finished job while its batch is unfinished", gap: "cleanup-deletes-jobs-of-unfinished-batch" do
    batch = GoodJob::Batch.enqueue do
      OkJob.set(queue: "first").perform_later
      OkJob.set(queue: "second").perform_later
    end
    GoodJob.perform_inline("first")

    cleanup

    expect(GoodJob::BatchRecord.find(batch.id)).not_to be_finished
    expect(GoodJob::Job.where(batch_id: batch.id).count).to eq 2
  end

  # UnfinishedKept. Someone retries the job between cleanup collecting ids and deleting by id.
  it "keeps a job that was retried after cleanup picked it", gap: "cleanup-deletes-retried-job" do
    DiscardedJob.perform_later
    GoodJob.perform_inline
    job = GoodJob::Job.first

    retried = false
    allow(GoodJob::Execution).to receive(:where).and_wrap_original do |original, *args|
      unless retried
        retried = true
        job.retry_job
      end
      original.call(*args)
    end
    cleanup

    expect(retried).to be true
    expect(GoodJob::Job.where(id: job.id, finished_at: nil)).to exist
  end

  # BatchOutlivesJobs. A job of a finished batch is retried.
  it "keeps a batch while it still has a job", gap: "cleanup-deletes-batch-with-job" do
    batch = GoodJob::Batch.enqueue { DiscardedJob.perform_later }
    GoodJob.perform_inline
    expect(GoodJob::BatchRecord.find(batch.id)).to be_finished

    GoodJob::Job.first.retry_job
    cleanup

    expect(GoodJob::Job.first).to have_attributes(batch_id: batch.id, finished_at: nil)
    expect(GoodJob::BatchRecord.where(id: batch.id)).to exist
  end
end
