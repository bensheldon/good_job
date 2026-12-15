# typed: ignore
# frozen_string_literal: true

# How GoodJob should handle one job, on the real code. See formal/README.md.
# The specification is the .tla file beside this one.
# Not part of the suite: bin/formal replay

require_relative "../gap_helper"

RSpec.describe "A job" do # rubocop:disable RSpec/DescribeClass
  let(:performing) { Concurrent::Array.new }
  let(:gates) { Concurrent::Array.new }
  let(:threads) { [] }

  before do
    performing_list = performing
    gate_list = gates
    stub_const "RetryError", Class.new(StandardError)
    stub_const "GatedJob", (Class.new(ActiveJob::Base) do
      self.queue_adapter = GoodJob::Adapter.new(execution_mode: :external)
      retry_on RetryError, wait: 0, attempts: 5

      define_method(:perform) do
        gate = { release: Concurrent::Event.new, retry: false }
        gate_list << gate
        performing_list << gate
        gate[:release].wait(10)
        performing_list.delete(gate)
        raise RetryError if gate[:retry]
      end
    end)
  end

  after do
    gates.each { |gate| gate[:release].set }
    threads.each(&:join)
  end

  # A worker thread of the process `lock_id`, which performs until its gate opens.
  def start_worker(lock_id, lock_strategy: :skiplocked)
    before = gates.size
    threads << Thread.new do
      Rails.application.executor.wrap do
        GoodJob::Job.perform_with_lock(lock_id: lock_id, lock_strategy: lock_strategy)
      end
    end
    wait_until(max: 5) { expect(gates.size).to eq(before + 1) }
    gates.last
  end

  def finish(gate, retry_job: false)
    gate[:retry] = retry_job
    gate[:release].set
    wait_until(max: 5) { expect(performing).not_to include(gate) }
  end

  def job
    GoodJob::Job.first
  end

  def terminate_connection_that_holds_the_advisory_lock
    backend_pid = PgLock.current_database.advisory_lock.pick(:pid)
    GoodJob::Job.connection_pool.with_connection { |conn| conn.execute("SELECT pg_terminate_backend(#{backend_pid})") }
    wait_until(max: 5) { expect(PgLock.current_database.advisory_lock.count).to eq 0 }
  end

  describe "a worker that lost its job" do
    # Fenced. A :skiplocked worker stalls, cleanup releases its job, and a second worker claims it.
    it "cannot put the job back to retry", gap: "completion-not-fenced" do
      stalled = GoodJob::Process.create!(id: SecureRandom.uuid)
      healthy = GoodJob::Process.create!(id: SecureRandom.uuid)
      GatedJob.perform_later

      first = start_worker(stalled.id)
      stalled.update_columns(updated_at: 6.minutes.ago) # rubocop:disable Rails/SkipsModelValidations
      GoodJob::Process.cleanup
      start_worker(healthy.id)

      finish(first, retry_job: true)

      expect(job).to have_attributes(locked_by_id: healthy.id, performed_at: be_present, finished_at: nil)
    end

    # Fenced, FinishedIsFinal. An :advisory worker loses its connection, and a second worker starts the job.
    it "cannot finish the job", gap: "completion-not-fenced" do
      second_id = SecureRandom.uuid
      GatedJob.perform_later
      first = start_worker(SecureRandom.uuid, lock_strategy: :advisory)
      terminate_connection_that_holds_the_advisory_lock
      start_worker(second_id, lock_strategy: :advisory)

      finish(first)

      expect(job).to have_attributes(locked_by_id: second_id, finished_at: nil)
    end

    # CompletionsRecorded. The same sequence: the first run did complete.
    it "still has its run recorded as completed", gap: "completed-run-recorded-as-interrupted" do
      GatedJob.perform_later
      first = start_worker(SecureRandom.uuid, lock_strategy: :advisory)
      terminate_connection_that_holds_the_advisory_lock
      start_worker(SecureRandom.uuid, lock_strategy: :advisory)

      finish(first)

      wait_until(max: 5) { expect(job.executions.order(:created_at).first.finished_at).to be_present }
      expect(job.executions.order(:created_at).first.error).to be_nil
    end

    # OwnerNamed. An :advisory worker loses its lock after it claimed the job and before it started it.
    it "does not start the job", gap: "advisory-start-without-lock" do
      second_id = SecureRandom.uuid
      claimed = Concurrent::Event.new
      go_on = Concurrent::Event.new
      GatedJob.perform_later

      first = Thread.new do
        Rails.application.executor.wrap do
          GoodJob::Job.perform_with_lock(lock_id: SecureRandom.uuid, lock_strategy: :advisory) do
            claimed.set
            go_on.wait(10)
          end
        end
      end
      threads << first
      expect(claimed.wait(5)).to be true
      terminate_connection_that_holds_the_advisory_lock
      start_worker(second_id, lock_strategy: :advisory)

      go_on.set
      first.join(2)

      expect(gates.size).to eq 1
      expect(job.locked_by_id).to eq second_id
    end
  end

  # EventuallyFinished. Cleanup deleted the record of a live process, the process claimed a job, and it was killed.
  it "is released when the process that owns it has no record", gap: "claim-outlives-process-record" do
    GatedJob.perform_later
    job.update_columns(locked_by_id: SecureRandom.uuid, locked_at: Time.current, lock_type: 1) # rubocop:disable Rails/SkipsModelValidations

    Timecop.travel(1.day.from_now) { GoodJob::Process.cleanup }

    expect(job.locked_by_id).to be_nil
  end

  # StoppedOwnsNothing. The process is asked to stop, and the job outlasts shutdown_timeout.
  it "is released when its process shuts down", gap: "shutdown-leaves-job-owned" do
    started = Concurrent::Event.new
    stub_const "STARTED", started
    stub_const "StubbornJob", (Class.new(ActiveJob::Base) do
      self.queue_adapter = GoodJob::Adapter.new(execution_mode: :external)
      define_method(:perform) { STARTED.set and Concurrent::Event.new.wait(30) }
    end)
    StubbornJob.perform_later
    capsule = GoodJob::Capsule.new(configuration: GoodJob::Configuration.new({ queues: "*", threads: 1, lock_strategy: :skiplocked }))
    capsule.start
    expect(started.wait(10)).to be true

    capsule.shutdown(timeout: 0.5) # what `good_job start` does on SIGTERM

    expect(job).to have_attributes(locked_by_id: nil, finished_at: nil)
  ensure
    GoodJob::CapsuleTracker.instances.clear
  end
end
