# typed: ignore
# frozen_string_literal: true

# How GoodJob should handle a batch that is enqueued again, retried, filled by
# Batch.enqueue_all, or changed from the dashboard, on the real code. See
# formal/README.md. The specification is batch/Batch.tla.
# Not part of the suite: bin/formal replay

require_relative "../gap_helper"

RSpec.describe "A batch that changes after it is created" do # rubocop:disable RSpec/DescribeClass
  let(:mode) { :external }
  let(:callbacks) { { on_finish: "CallbackJob", on_success: "CallbackJob", on_discard: "CallbackJob" } }

  before do
    ActiveJob::Base.queue_adapter = GoodJob::Adapter.new(execution_mode: mode)
    stub_const "OkJob", Class.new(ActiveJob::Base) { define_method(:perform) { |*| nil } }
    stub_const "FailJob", (Class.new(ActiveJob::Base) do
      discard_on StandardError
      define_method(:perform) { raise "boom" }
    end)
    stub_const "FailOnceJob", (Class.new(ActiveJob::Base) do
      discard_on StandardError
      define_method(:perform) { raise "boom" if executions == 1 }
    end)
    stub_const "LimitedJob", (Class.new(ActiveJob::Base) do
      include GoodJob::ActiveJobExtensions::Concurrency

      good_job_control_concurrency_with(enqueue_limit: 1, key: -> { arguments.first.to_s })
      define_method(:perform) { |*| nil }
    end)
    stub_const "CallbackJob", (Class.new(ActiveJob::Base) do
      self.queue_name = "callbacks"
      define_method(:perform) { |_batch, _context| nil }
    end)
  end

  def events(batch)
    GoodJob::Job.where(batch_callback_id: batch.id).order(:created_at).map do |job|
      job.serialized_params["arguments"].last["event"]["value"]
    end
  end

  # NoCallbacksWhileFilling. The second enqueue resets the batch, and a pass runs before it adds its jobs.
  context "when inline" do
    let(:mode) { :inline }

    it "runs no callback before an enqueue again has added its jobs", gap: "reenqueue-keeps-enqueued-at" do
      batch = GoodJob::Batch.enqueue(**callbacks) { OkJob.perform_later }
      batch.reload
      batch.enqueue([LimitedJob.new("a"), LimitedJob.new("b")])

      last_job = GoodJob::Job.where(batch_id: batch.id).maximum(:created_at)
      expect(events(batch).tally).to eq("success" => 2, "finish" => 2)
      expect(GoodJob::Job.where(batch_callback_id: batch.id).order(:created_at).third.created_at).to be > last_job
    end

    # NoCallbacksWhileFilling. enqueue_all marks the batch enqueued, and then adds limited jobs one at a time.
    it "runs no callback before enqueue_all has added its jobs", gap: "enqueue-all-enqueued-before-jobs" do
      batch = GoodJob::Batch.new(**callbacks)
      GoodJob::Batch.enqueue_all([[batch, [LimitedJob.new("a"), LimitedJob.new("b")]]])

      last_job = GoodJob::Job.where(batch_id: batch.id).maximum(:created_at)
      expect(GoodJob::Job.where(batch_callback_id: batch.id).minimum(:created_at)).to be > last_job
    end
  end

  # EventuallyFinished. Concurrency limits refuse every job that enqueue_all adds.
  it "finishes after enqueue_all when every job was refused", gap: "enqueue-all-skips-final-pass" do
    LimitedJob.perform_later("a")
    batch = GoodJob::Batch.new(**callbacks)
    GoodJob::Batch.enqueue_all([[batch, [LimitedJob.new("a")]]])
    GoodJob.perform_inline

    expect(GoodJob::Job.where(batch_id: batch.id).count).to eq 0
    expect(events(batch)).to contain_exactly("success", "finish")
  end

  # JobsFinishedRecorded. Batch#retry on an instance that was loaded before the job was discarded.
  it "is reset by a retry on an instance that was not reloaded", gap: "stale-batch-retry" do
    batch = GoodJob::Batch.enqueue(**callbacks) { FailOnceJob.perform_later }
    GoodJob.perform_inline
    batch.retry
    GoodJob.perform_inline

    expect(batch.reload).to be_succeeded
    expect(events(batch)).to include("success")
  end

  # SuccessMeansNoneDiscarded. A job is discarded while the batch is filled with add.
  it "keeps a discard from before its first enqueue", gap: "first-enqueue-forgets-discard" do
    batch = GoodJob::Batch.new(**callbacks)
    batch.add { FailJob.perform_later }
    GoodJob.perform_inline("default")
    batch.reload
    batch.enqueue

    expect(events(batch)).to contain_exactly("discard", "finish")
  end

  # SuccessMeansNoneDiscarded, DiscardCallbackMeansDiscard. A job discarded in an earlier stage stays
  # discarded after the batch is enqueued again: on_success does not run, and on_discard does not run again.
  it "runs no on_success while a job from an earlier stage stays discarded", gap: "reenqueue-clears-discard" do
    batch = GoodJob::Batch.enqueue(**callbacks) { FailJob.perform_later }
    GoodJob.perform_inline
    batch.reload
    batch.enqueue { OkJob.perform_later }
    GoodJob.perform_inline

    expect(events(batch)).to contain_exactly("discard", "finish", "finish")
    expect(batch.reload).to be_discarded
  end

  # SuccessMeansNoneDiscarded. Two jobs are discarded, and only one is retried with Job#retry_job.
  it "runs no on_success while another job stays discarded after one is retried" do
    batch = GoodJob::Batch.enqueue(**callbacks) { 2.times { FailOnceJob.perform_later } }
    GoodJob.perform_inline
    GoodJob::Job.where(batch_id: batch.id).first.retry_job
    GoodJob.perform_inline

    expect(events(batch)).not_to include("success")
  end

  describe "when a job is discarded from the dashboard" do
    # EventuallyJobsFinished, EventuallyFinished. It was the last unfinished job.
    it "finishes the batch", gap: "dashboard-discard-skips-batch" do
      batch = GoodJob::Batch.enqueue(**callbacks) { OkJob.perform_later }
      GoodJob::Job.find_by(batch_id: batch.id).discard_job("manual")
      GoodJob.perform_inline

      expect(events(batch)).to contain_exactly("discard", "finish")
      expect(batch.reload).to be_finished
    end

    # SuccessMeansNoneDiscarded. Another job of the batch finishes later.
    it "does not run on_success", gap: "dashboard-discard-skips-batch" do
      batch = GoodJob::Batch.enqueue(**callbacks) { 2.times { OkJob.perform_later } }
      GoodJob::Job.where(batch_id: batch.id).first.discard_job("manual")
      GoodJob.perform_inline

      expect(events(batch)).to contain_exactly("discard", "finish")
    end
  end

  # EventuallyFinished. A running job is moved into the batch from another thread.
  it "finishes after a running job is moved into it", gap: "moved-job-checks-old-batch" do
    stub_const "MOVE", []
    stub_const "MovedJob", Class.new(ActiveJob::Base) { define_method(:perform) { Thread.new { MOVE.first.call }.join } }
    batch = GoodJob::Batch.new(**callbacks)
    job = MovedJob.perform_later
    MOVE << -> { Rails.application.executor.wrap { batch.enqueue([job]) } }
    GoodJob.perform_inline

    expect(GoodJob::Job.find(job.job_id).batch_id).to eq batch.id
    expect(events(batch)).to contain_exactly("success", "finish")
  end

  # NoCallbacksWhileFilling. Batch#retry when the job class enqueues after the transaction commits:
  # a callback job finishes between the reset and the retry of the jobs.
  it "runs no callback before a retry has retried its jobs", gap: "retry-deferred-window" do
    skip "needs enqueue_after_transaction_commit" unless FailOnceJob.respond_to?(:enqueue_after_transaction_commit=)

    FailOnceJob.enqueue_after_transaction_commit = true
    batch = GoodJob::Batch.enqueue(**callbacks) { FailOnceJob.perform_later }
    GoodJob.perform_inline("default")
    batch.reload
    fired = false
    allow_any_instance_of(GoodJob::Job).to receive(:retry_job).and_wrap_original do |original, *args|
      unless fired
        fired = true
        Thread.new { Rails.application.executor.wrap { GoodJob::BatchRecord.find(batch.id)._continue_discard_or_finish } }.join
      end
      original.call(*args)
    end
    batch.retry

    expect(fired).to be true
    expect(events(batch)).to contain_exactly("discard", "finish")
  end

  # An accepted limit, not specified. A callback class that was renamed or removed: the pass
  # raises, and the batch never records that its jobs finished. This is what GoodJob does today.
  it "never records that its jobs finished when a callback class cannot be loaded", gap: "missing-callback-class-strands-batch" do
    batch = GoodJob::Batch.enqueue(on_finish: "RenamedAwayJob") { OkJob.perform_later }

    expect { GoodJob.perform_inline }.to raise_error(NameError)
    expect(batch.reload.jobs_finished_at).to be_nil
  end

  # JobsFinishedRecorded. One discarded job is retried with Job#retry_job.
  it "is opened again when one of its discarded jobs is retried", gap: "retry-job-does-not-reopen-batch" do
    batch = GoodJob::Batch.enqueue(**callbacks) { FailOnceJob.perform_later }
    GoodJob.perform_inline
    GoodJob::Job.find_by(batch_id: batch.id).retry_job
    GoodJob.perform_inline

    expect(events(batch)).to include("success")
  end
end
