# typed: ignore
# frozen_string_literal: true

# Replays on the real code the traces in which today's design breaks a promise of IDEAL.md.
# Not part of the suite: bundle exec rspec formal/batch/batch_spec.rb

require_relative "../../spec/rails_helper"

RSpec.describe "Batch model findings" do # rubocop:disable RSpec/DescribeClass
  # The passes of _continue_discard_or_finish that jobs owe the batch, held back
  # so that the example can run them in the order of the trace.
  let(:passes) { {} }

  before do
    POSTGRES_NOTICES.clear
    ActiveJob::Base.queue_adapter = GoodJob::Adapter.new(execution_mode: :external)

    stub_const "EVENTS", Concurrent::Array.new
    stub_const "OkJob", Class.new(ActiveJob::Base) { define_method(:perform) { nil } }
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

  # main, SuccessMeansNoneDiscarded: both jobs finish, one discarded; the other job's pass runs first
  it "enqueues on_success for a batch with a discarded job" do
    batch = GoodJob::Batch.enqueue(on_success: "CallbackJob", on_discard: "CallbackJob") do
      DiscardedJob.perform_later
      OkJob.perform_later
    end
    GoodJob.perform_inline
    expect(record(batch).jobs.discarded.count).to eq 1

    passes.fetch("OkJob").call

    expect(callback_events).to eq ["success"]
    expect(record(batch)).to have_attributes(discarded_at: nil)
  end

  # main, FinishedAfterCallbacks and CallbackFindsBatch: the other job's pass, on_finish runs and finishes the batch,
  # the discarded job's pass, cleanup, and then on_discard runs
  it "enqueues on_discard after the batch finished, and cleanup deletes the batch under it" do
    batch = GoodJob::Batch.enqueue(on_finish: "CallbackJob", on_discard: "CallbackJob") do
      DiscardedJob.perform_later
      OkJob.perform_later
    end
    GoodJob.perform_inline

    passes.fetch("OkJob").call
    GoodJob.perform_inline # the on_finish job, and its pass
    expect(record(batch)).to be_finished

    passes.fetch("DiscardedJob").call
    expect(callback_events(GoodJob::Job.where(finished_at: nil))).to eq ["discard"]
    expect(record(batch)).to be_finished

    GoodJob.cleanup_preserved_jobs(older_than: 0, include_discarded: true)
    expect { GoodJob.perform_inline }.to raise_error(ActiveJob::DeserializationError, /Couldn't find GoodJob::BatchRecord/)
    expect(EVENTS).to eq [:finish]
  end

  # main_kills, EventuallyJobsFinished and EventuallyFinished: the first job finishes and makes its pass,
  # the second finishes and its process is killed before its pass
  it "never finishes a batch when a process is killed between saving its job and its pass" do
    stub_const "OtherOkJob", Class.new(OkJob)
    batch = GoodJob::Batch.enqueue(on_finish: "CallbackJob") do
      OkJob.set(queue: "first").perform_later
      OtherOkJob.set(queue: "second").perform_later
    end
    GoodJob.perform_inline("first")
    passes.fetch("OkJob").call
    GoodJob.perform_inline("second")
    passes.delete("OtherOkJob") # LosePass: the process is gone before perform_unlocked

    GoodJob.perform_inline
    Timecop.travel(1.day.from_now) do
      GoodJob.cleanup_preserved_jobs(older_than: 0, include_discarded: true)
      GoodJob::Process.cleanup
      GoodJob.perform_inline
    end

    expect(record(batch)).to have_attributes(jobs_finished_at: nil, finished_at: nil)
    expect(EVENTS).to be_empty
  end

  # main_changing, NoCallbacksWhileFilling: a job is discarded and makes its pass before the batch is enqueued
  it "enqueues on_discard for a batch that has not been enqueued yet" do
    batch = GoodJob::Batch.new(on_discard: "CallbackJob", on_finish: "CallbackJob")
    batch.add { DiscardedJob.perform_later }
    GoodJob.perform_inline("default")
    passes.fetch("DiscardedJob").call

    expect(record(batch)).to have_attributes(enqueued_at: nil)
    expect(callback_events).to eq ["discard"]
  end

  # main_changing, DiscardCallbackMeansDiscard: the batch finishes, a job is added late, and it is discarded
  it "enqueues on_discard on a finished batch when a job that was added late is discarded" do
    batch = GoodJob::Batch.enqueue(on_discard: "CallbackJob") { OkJob.perform_later }
    GoodJob.perform_inline
    passes.fetch("OkJob").call
    expect(record(batch)).to be_finished
    expect(callback_events).to be_empty

    batch.add { DiscardedJob.perform_later }
    GoodJob.perform_inline
    passes.fetch("DiscardedJob").call

    expect(callback_events).to eq ["discard"]
    expect(record(batch)).to be_finished
  end

  # pr1937_deferred, FinishedAfterCallbacks: both jobs finish, the first pass defers on_finish,
  # and the second pass runs before the insert
  it "finishes the batch in the pass of a second job before a deferred callback job is inserted" do
    skip "needs #1937" unless GoodJob::BatchRecord.private_method_defined?(:enqueue_callback_job)

    CallbackJob.enqueue_after_transaction_commit = true
    stub_const "OtherOkJob", Class.new(OkJob)
    batch = GoodJob::Batch.enqueue(on_finish: "CallbackJob") do
      OkJob.perform_later
      OtherOkJob.perform_later
    end
    GoodJob.perform_inline

    finished_before_insert = nil
    allow(ActiveRecord).to receive(:after_all_transactions_commit).and_wrap_original do |original, &insert|
      original.call do
        passes.fetch("OtherOkJob").call # the other thread gets the batch's lock first
        finished_before_insert = [record(batch).finished_at.present?, callback_events]
        insert.call
      end
    end
    passes.fetch("OkJob").call

    expect(finished_before_insert).to eq [true, []]
    expect(callback_events(GoodJob::Job.where(finished_at: nil))).to eq ["finish"]
  end
end
