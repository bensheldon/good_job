# typed: ignore
# frozen_string_literal: true

# Replays on the real code the traces in which today's design breaks a promise of IDEAL.md.
# Not part of the suite: bundle exec rspec formal/job_lock/job_lock_spec.rb

require_relative "../../spec/rails_helper"

RSpec.describe "JobLock model findings" do # rubocop:disable RSpec/DescribeClass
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

  # skiplocked_faults_advisory_heartbeat, OnePerformer: RowClaim(s1), RowStart(s1), Drop(s1), Cleanup(s2,s1), RowClaim(s2), RowStart(s2)
  it "performs a job twice at once after the heartbeat connection of a :skiplocked worker drops" do
    pool = GoodJob::Process.connection_pool
    heartbeat = pool.checkout
    backend_pid = heartbeat.select_value("SELECT pg_backend_pid()")
    dropped = GoodJob::Process.find_or_create_record(id: SecureRandom.uuid, with_advisory_lock: true, advisory_lock_connection: heartbeat)
    GatedJob.perform_later

    start_worker(dropped.id)
    expect(GoodJob::Process.inactive).to be_empty

    GoodJob::Process.connection_pool.with_connection { |conn| conn.execute("SELECT pg_terminate_backend(#{backend_pid})") } # Drop(s1)
    pool.remove(heartbeat)
    wait_until(max: 5) { expect(GoodJob::Process.inactive.map(&:id)).to eq [dropped.id] }

    GoodJob::Process.cleanup # Cleanup(s2, s1)
    start_worker(SecureRandom.uuid)

    expect(performing.size).to eq 2
  end

  # skiplocked_faults, Fenced and OnePerformer: ..., Lapse(s1), Cleanup(s2,s1), RowClaim(s2), Finish(s1), then a third worker
  it "lets a third worker in when the worker that lost its claim finishes with a retry" do
    lapsed = GoodJob::Process.create!(id: SecureRandom.uuid)
    healthy = GoodJob::Process.create!(id: SecureRandom.uuid)
    GatedJob.perform_later

    first = start_worker(lapsed.id)
    lapsed.update_columns(updated_at: 6.minutes.ago) # Lapse(s1) # rubocop:disable Rails/SkipsModelValidations
    GoodJob::Process.cleanup
    start_worker(healthy.id)

    finish(first, retry_job: true)
    wait_until(max: 5) { expect(GoodJob::Job.first.locked_by_id).to be_nil } # s2 is performing, and healthy

    start_worker(SecureRandom.uuid)
    expect(performing.size).to eq 2
  end

  # advisory_faults, Fenced and CompletionsRecorded: AdvisoryClaim(a1), AdvisoryStart(a1), JobDrop(a1), AdvisoryClaim(a2), AdvisoryStart(a2)
  it "performs a job twice at once after the connection of an :advisory worker drops" do
    GatedJob.perform_later
    first = start_worker(SecureRandom.uuid, lock_strategy: :advisory)

    backend_pid = PgLock.current_database.advisory_lock.pick(:pid)
    GoodJob::Job.connection_pool.with_connection { |conn| conn.execute("SELECT pg_terminate_backend(#{backend_pid})") } # JobDrop(a1)
    wait_until(max: 5) { expect(PgLock.current_database.advisory_lock.count).to eq 0 }

    start_worker(SecureRandom.uuid, lock_strategy: :advisory)
    expect(performing.size).to eq 2

    # The first worker reconnects without noticing, and finishes the job under the second.
    finish(first)
    wait_until(max: 5) { expect(GoodJob::Job.first.finished_at).to be_present }
    expect(performing.size).to eq 1

    # CompletionsRecorded: the first run completed, and its execution says it was interrupted.
    first_execution = GoodJob::Job.first.executions.order(:created_at).first
    expect(first_execution).to have_attributes(finished_at: be_present, error: start_with("GoodJob::InterruptedError"))
  end

  # skiplocked_faults_advisory_heartbeat, EventuallyFinished: Drop(s1), Cleanup(s2,s1), RowClaim(s1), Crash(s1)
  it "never releases a claim whose process record cleanup has already deleted" do
    GatedJob.perform_later
    GoodJob::Job.first.update_columns(locked_by_id: SecureRandom.uuid, locked_at: Time.current, lock_type: 1) # rubocop:disable Rails/SkipsModelValidations

    GoodJob::Process.cleanup
    Timecop.travel(1.day.from_now) { GoodJob::Process.cleanup }

    expect(GoodJob::Job.first.locked_by_id).to be_present
    expect(GoodJob::Job.perform_with_lock(lock_id: SecureRandom.uuid, lock_strategy: :skiplocked)).to be_nil
  end
end
