# typed: ignore
# frozen_string_literal: true

# How GoodJob should handle one batch, on the real code. See formal/README.md.
# The specification is the .tla file beside this one.
# Not part of the suite: bin/formal replay

require_relative "../gap_helper"

RSpec.describe "A batch" do # rubocop:disable RSpec/DescribeClass
  # After a job finishes, its worker makes a pass over the batch
  # (_continue_discard_or_finish). The passes are held back here, so that an
  # example can make them in the order that it needs.
  let(:passes) { {} }

  before do
    ActiveJob::Base.queue_adapter = GoodJob::Adapter.new(execution_mode: :external)

    stub_const "EVENTS", Concurrent::Array.new
    stub_const "OkJob", Class.new(ActiveJob::Base) { define_method(:perform) { nil } }
    stub_const "OtherOkJob", Class.new(OkJob)
    stub_const "DiscardedJob", (Class.new(ActiveJob::Base) do
      discard_on StandardError
      define_method(:perform) { raise "discard me" }
    end)
    stub_const "CallbackJob", (Class.new(ActiveJob::Base) do
      define_method(:perform) { |_batch, options| EVENTS << options[:event] }
    end)

    held = passes
    allow_any_instance_of(GoodJob::Job).to receive(:continue_discard_or_finish_batch).and_wrap_original do |original|
      job = original.receiver
      job.batch_callback_id ? original.call : held[job.job_class] = original
    end
  end

  def record(batch)
    GoodJob::BatchRecord.find(batch.id)
  end

  def callback_events(scope = GoodJob::Job.all)
    scope.where.not(batch_callback_id: nil).map { |job| job.serialized_params.dig("arguments", 1, "event", "value") }
  end

  def cleanup
    GoodJob.cleanup_preserved_jobs(older_than: 0, include_discarded: true)
  end

  describe "with a discarded job, when another job's pass runs first" do
    let!(:batch) do
      GoodJob::Batch.enqueue(on_success: "CallbackJob", on_discard: "CallbackJob", on_finish: "CallbackJob") do
        DiscardedJob.perform_later
        OkJob.perform_later
      end
    end

    before { GoodJob.perform_inline }

    # SuccessMeansNoneDiscarded
    it "runs on_discard and not on_success", gap: "batch-learns-of-discard-from-one-pass" do
      passes.fetch("OkJob").call

      expect(callback_events).to contain_exactly("discard", "finish")
    end

    # FinishedAfterCallbacks, CallbackFindsBatch
    it "is not finished, or deleted, before on_discard has run", gap: "batch-learns-of-discard-from-one-pass" do
      passes.fetch("OkJob").call
      GoodJob.perform_inline # the callback jobs that are enqueued so far
      passes.fetch("DiscardedJob").call
      cleanup

      expect { GoodJob.perform_inline }.not_to raise_error
      expect(EVENTS).to contain_exactly(:discard, :finish)
    end
  end

  # FinishedAfterCallbacks. Two jobs finish at once, and the callback job is enqueued after the transaction commits.
  it "is not finished before a deferred callback job is inserted", gap: "batch-finishes-before-deferred-callback" do
    CallbackJob.enqueue_after_transaction_commit = true
    batch = GoodJob::Batch.enqueue(on_finish: "CallbackJob") do
      OkJob.perform_later
      OtherOkJob.perform_later
    end
    GoodJob.perform_inline

    finished_before_insert = nil
    allow(ActiveRecord).to receive(:after_all_transactions_commit).and_wrap_original do |original, &insert|
      original.call do
        if finished_before_insert.nil?
          passes.fetch("OtherOkJob").call # the other job's pass gets the batch's lock first
          finished_before_insert = record(batch).finished_at.present?
        end
        insert.call
      end
    end
    passes.fetch("OkJob").call

    expect(finished_before_insert).to be false
  end

  # EventuallyJobsFinished. The process is killed after it saved the job and before its pass.
  it "finishes after a process is killed between saving a job and its pass", gap: "batch-pass-lost-with-its-process" do
    batch = GoodJob::Batch.enqueue(on_finish: "CallbackJob") do
      OkJob.set(queue: "first").perform_later
      OtherOkJob.set(queue: "second").perform_later
    end
    GoodJob.perform_inline("first")
    passes.fetch("OkJob").call
    GoodJob.perform_inline("second")
    passes.delete("OtherOkJob") # the process is gone before perform_unlocked

    Timecop.travel(1.day.from_now) do
      GoodJob::Process.cleanup
      GoodJob.perform_inline
    end

    expect(record(batch).jobs_finished_at).to be_present
  end

  # NoCallbacksWhileFilling
  it "runs no callback while it is still being filled", gap: "on-discard-before-batch-is-enqueued" do
    batch = GoodJob::Batch.new(on_discard: "CallbackJob", on_finish: "CallbackJob")
    batch.add { DiscardedJob.perform_later }
    GoodJob.perform_inline("default")
    passes.fetch("DiscardedJob").call

    expect(record(batch).enqueued_at).to be_nil
    expect(callback_events).to be_empty
  end

  # DiscardCallbackMeansDiscard. `add` adds a job without running the batch's callbacks again.
  it "runs no callback for a job that is added after it finished", gap: "late-job-triggers-on-discard" do
    batch = GoodJob::Batch.enqueue(on_discard: "CallbackJob") { OkJob.perform_later }
    GoodJob.perform_inline
    passes.fetch("OkJob").call
    expect(record(batch)).to be_finished

    batch.add { DiscardedJob.perform_later }
    GoodJob.perform_inline
    passes.fetch("DiscardedJob").call

    expect(callback_events).to be_empty
  end
end
