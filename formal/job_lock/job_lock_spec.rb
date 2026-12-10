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

  # skiplocked_faults_advisory_heartbeat, OnePerformer: a worker performs, its LISTEN connection is lost,
  # another process's cleanup releases the job, and a second worker claims it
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

  # skiplocked_faults, Fenced and OnePerformer: a worker stalls, cleanup releases its job, a second worker claims it,
  # the first finishes with a retry, and a third worker joins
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

  # advisory_faults, Fenced and CompletionsRecorded: a worker performs, its connection is lost,
  # and a second worker locks and starts the job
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

  # advisory_faults, OwnerNamed: a worker locks the job, its connection is lost, a second worker locks and starts,
  # and then the first one starts
  it "lets an :advisory worker that lost its lock start the job and write itself over the owner" do
    GatedJob.perform_later
    first_id = SecureRandom.uuid
    second_id = SecureRandom.uuid
    claimed = Concurrent::Event.new
    go_on = Concurrent::Event.new

    # The first worker has claimed the job and has not started it yet.
    threads << Thread.new do
      Rails.application.executor.wrap do
        GoodJob::Job.perform_with_lock(lock_id: first_id, lock_strategy: :advisory) do
          claimed.set
          go_on.wait(10)
        end
      end
    end
    expect(claimed.wait(5)).to be true

    backend_pid = PgLock.current_database.advisory_lock.pick(:pid)
    GoodJob::Job.connection_pool.with_connection { |conn| conn.execute("SELECT pg_terminate_backend(#{backend_pid})") } # JobDrop(a1)
    wait_until(max: 5) { expect(PgLock.current_database.advisory_lock.count).to eq 0 }

    start_worker(second_id, lock_strategy: :advisory)
    expect(GoodJob::Job.first.locked_by_id).to eq second_id

    go_on.set # the first worker starts, without its lock
    wait_until(max: 5) { expect(gates.size).to eq 2 }

    expect(performing.size).to eq 2
    expect(GoodJob::Job.first.locked_by_id).to eq first_id
  end

  # skiplocked_faults_advisory_heartbeat, EventuallyFinished: a process's LISTEN connection is lost, cleanup deletes
  # its record, it claims a job, and it is killed
  it "never releases a claim whose process record cleanup has already deleted" do
    GatedJob.perform_later
    GoodJob::Job.first.update_columns(locked_by_id: SecureRandom.uuid, locked_at: Time.current, lock_type: 1) # rubocop:disable Rails/SkipsModelValidations

    GoodJob::Process.cleanup
    Timecop.travel(1.day.from_now) { GoodJob::Process.cleanup }

    expect(GoodJob::Job.first.locked_by_id).to be_present
    expect(GoodJob::Job.perform_with_lock(lock_id: SecureRandom.uuid, lock_strategy: :skiplocked)).to be_nil
  end

  # skiplocked_stops, StoppedOwnsNothing: a worker performs, and its process is asked to stop
  it "leaves a job owned by a process that shut down in an orderly way" do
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

    capsule.shutdown(timeout: 0.5) # what `good_job start` does on SIGTERM; the job outlasts shutdown_timeout

    # The job's thread was killed. Its cleanup ran, and Active Record rolled it back.
    job = GoodJob::Job.first
    expect(job).to have_attributes(locked_by_id: be_present, finished_at: nil)
    expect(GoodJob::Process.where(id: job.locked_by_id)).to exist

    # Nobody can take the job until the dead process's heartbeat is five minutes old.
    GoodJob::Process.cleanup
    expect(job.reload.locked_by_id).to be_present
    expect(GoodJob::Job.perform_with_lock(lock_id: SecureRandom.uuid, lock_strategy: :skiplocked)).to be_nil

    Timecop.travel(6.minutes.from_now) { GoodJob::Process.cleanup }
    expect(job.reload.locked_by_id).to be_nil
  ensure
    GoodJob::CapsuleTracker.instances.clear
  end
end
