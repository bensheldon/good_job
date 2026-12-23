# frozen_string_literal: true

require 'rails_helper'

describe GoodJob do
  let(:configuration) { GoodJob::Configuration.new({ queues: 'mice:1', poll_interval: -1 }) }

  describe '.shutdown' do
    it 'shuts down all capsules' do
      capsule = GoodJob::Capsule.new(configuration: configuration)
      capsule.start
      expect { described_class.shutdown }.to change(capsule, :shutdown?).from(false).to(true)
    end
  end

  describe '.shutdown?' do
    it 'returns whether any capsules are running' do
      expect do
        capsule = GoodJob::Capsule.new(configuration: configuration)
        capsule.start
      end.to change(described_class, :shutdown?).from(true).to(false)

      expect do
        described_class.shutdown
      end.to change(described_class, :shutdown?).from(false).to(true)
    end
  end

  describe '.restart' do
    it 'does nothing when there are no capsule instances' do
      GoodJob::Capsule.instances.clear
      expect { described_class.restart }.not_to change(described_class, :shutdown?).from(true)
    end

    it 'restarts all capsule instances' do
      capsule = GoodJob::Capsule.new(configuration: configuration)
      expect { described_class.restart }.to change(capsule, :shutdown?).from(true).to(false)
      capsule.shutdown

      described_class.shutdown
    end

    context 'when given a positive timeout' do
      it 'starts capsules that have not been started' do
        capsule = GoodJob::Capsule.new(configuration: configuration)
        expect { described_class.restart(timeout: 5) }.to change(capsule, :shutdown?).from(true).to(false)

        described_class.shutdown
      end

      it 'stops and starts running capsules again' do
        capsules = Array.new(2) { GoodJob::Capsule.new(configuration: configuration) }
        capsules.each(&:start)
        original_schedulers = GoodJob::Scheduler.instances.dup
        expect(original_schedulers).to be_present

        described_class.restart(timeout: 5)

        expect(capsules).to all(be_running)
        expect(capsules.map(&:shutdown?)).to eq [false, false]
        expect(original_schedulers).to all(be_shutdown)
        expect(GoodJob::Scheduler.instances).to be_present
        expect(GoodJob::Scheduler.instances & original_schedulers).to be_empty
        expect(GoodJob::Scheduler.instances.map(&:shutdown?)).to all(be false)

        described_class.shutdown
      end
    end

    context 'when in webserver but not in async mode' do
      before do
        allow(described_class.configuration).to receive_messages(execution_mode: :external, in_webserver?: true)
      end

      it 'does not start capsules' do
        GoodJob::Capsule.new(configuration: configuration)
        expect { described_class.restart }.not_to change(described_class, :shutdown?).from(true)
      end
    end
  end

  describe '.prune' do
    it 'removes shut down instances from the registries' do
      capsule = GoodJob::Capsule.new(configuration: configuration)
      capsule.start
      scheduler = GoodJob::Scheduler.instances.last
      notifier = GoodJob::Notifier.instances.last

      described_class.prune
      expect(GoodJob::Capsule.instances).to include(capsule)
      expect(GoodJob::Scheduler.instances).to include(scheduler)

      capsule.shutdown
      described_class.prune
      expect(GoodJob::Capsule.instances).not_to include(capsule)
      expect(GoodJob::Scheduler.instances).not_to include(scheduler)
      expect(GoodJob::Notifier.instances).not_to include(notifier)
      expect(GoodJob::SharedExecutor.instances).not_to include(capsule.instance_variable_get(:@shared_executor))
      expect(GoodJob::CapsuleTracker.instances).not_to include(capsule.tracker)
    end

    it 're-registers a pruned capsule when it is started again' do
      capsule = GoodJob::Capsule.new(configuration: configuration)
      described_class.prune
      expect(GoodJob::Capsule.instances).not_to include(capsule)

      capsule.start
      expect(GoodJob::Capsule.instances).to include(capsule)
      expect { described_class.shutdown }.to change(capsule, :shutdown?).from(false).to(true)
    end
  end

  describe '.cleanup_preserved_jobs' do
    let!(:recent_job) { GoodJob::Job.create!(active_job_id: SecureRandom.uuid, finished_at: 12.hours.ago) }
    let!(:old_unfinished_job) { GoodJob::Job.create!(active_job_id: SecureRandom.uuid, scheduled_at: 15.days.ago, finished_at: nil) }
    let!(:old_finished_job) { GoodJob::Job.create!(active_job_id: SecureRandom.uuid, finished_at: 15.days.ago) }
    let!(:old_finished_job_execution) { GoodJob::Execution.create!(active_job_id: old_finished_job.active_job_id, finished_at: 16.days.ago) }
    let!(:old_discarded_job) { GoodJob::Job.create!(active_job_id: SecureRandom.uuid, finished_at: 15.days.ago, error: "Error") }
    let!(:old_batch) { GoodJob::BatchRecord.create!(jobs_finished_at: 14.days.ago, finished_at: 15.days.ago) }

    it 'deletes finished jobs' do
      destroyed_records_count = described_class.cleanup_preserved_jobs(in_batches_of: 1)

      expect(destroyed_records_count).to eq 4

      expect { recent_job.reload }.not_to raise_error
      expect { old_unfinished_job.reload }.not_to raise_error
      expect { old_finished_job.reload }.to raise_error ActiveRecord::RecordNotFound
      expect { old_finished_job_execution.reload }.to raise_error ActiveRecord::RecordNotFound
      expect { old_discarded_job.reload }.to raise_error ActiveRecord::RecordNotFound
      expect { old_batch.reload }.to raise_error ActiveRecord::RecordNotFound
    end

    it 'takes arguments' do
      destroyed_records_count = described_class.cleanup_preserved_jobs(older_than: 10.seconds)

      expect(destroyed_records_count).to eq 5

      expect { recent_job.reload }.to raise_error ActiveRecord::RecordNotFound
      expect { old_unfinished_job.reload }.not_to raise_error
      expect { old_finished_job.reload }.to raise_error ActiveRecord::RecordNotFound
      expect { old_finished_job_execution.reload }.to raise_error ActiveRecord::RecordNotFound
      expect { old_discarded_job.reload }.to raise_error ActiveRecord::RecordNotFound
      expect { old_batch.reload }.to raise_error ActiveRecord::RecordNotFound
    end

    it 'is instrumented' do
      payloads = []
      callback = proc { |*args| payloads << args }

      ActiveSupport::Notifications.subscribed(callback, "cleanup_preserved_jobs.good_job") do
        described_class.cleanup_preserved_jobs
      end

      expect(payloads.size).to eq 1
    end

    it "respects the cleanup_discarded_jobs? configuration" do
      allow(described_class.configuration).to receive(:env).and_return ENV.to_hash.merge({ 'GOOD_JOB_CLEANUP_DISCARDED_JOBS' => 'false' })
      destroyed_records_count = described_class.cleanup_preserved_jobs

      expect(destroyed_records_count).to eq 3

      expect { recent_job.reload }.not_to raise_error
      expect { old_unfinished_job.reload }.not_to raise_error
      expect { old_finished_job.reload }.to raise_error ActiveRecord::RecordNotFound
      expect { old_finished_job_execution.reload }.to raise_error ActiveRecord::RecordNotFound
      expect { old_discarded_job.reload }.not_to raise_error
      expect { old_batch.reload }.to raise_error ActiveRecord::RecordNotFound
    end

    it "can override cleanup_discarded_jobs? configuration" do
      allow(described_class.configuration).to receive(:env).and_return ENV.to_hash.merge({ 'GOOD_JOB_CLEANUP_DISCARDED_JOBS' => 'false' })
      destroyed_records_count = described_class.cleanup_preserved_jobs(include_discarded: true)

      expect(destroyed_records_count).to eq 4

      expect { recent_job.reload }.not_to raise_error
      expect { old_unfinished_job.reload }.not_to raise_error
      expect { old_finished_job.reload }.to raise_error ActiveRecord::RecordNotFound
      expect { old_finished_job_execution.reload }.to raise_error ActiveRecord::RecordNotFound
      expect { old_discarded_job.reload }.to raise_error ActiveRecord::RecordNotFound
      expect { old_batch.reload }.to raise_error ActiveRecord::RecordNotFound
    end

    context "when discarded jobs have their own retention period" do
      let!(:older_discarded_job) { GoodJob::Job.create!(active_job_id: SecureRandom.uuid, finished_at: 40.days.ago, error: "Error") }
      let!(:old_discarded_batch) { GoodJob::BatchRecord.create!(jobs_finished_at: 14.days.ago, finished_at: 15.days.ago, discarded_at: 15.days.ago) }
      let!(:older_discarded_batch) { GoodJob::BatchRecord.create!(jobs_finished_at: 40.days.ago, finished_at: 40.days.ago, discarded_at: 40.days.ago) }

      it "keeps discarded jobs and batches until that period passes" do
        destroyed_records_count = described_class.cleanup_preserved_jobs(discarded_older_than: 30.days)

        expect(destroyed_records_count).to eq 5

        expect { old_finished_job.reload }.to raise_error ActiveRecord::RecordNotFound
        expect { old_finished_job_execution.reload }.to raise_error ActiveRecord::RecordNotFound
        expect { old_batch.reload }.to raise_error ActiveRecord::RecordNotFound
        expect { old_discarded_job.reload }.not_to raise_error
        expect { old_discarded_batch.reload }.not_to raise_error
        expect { older_discarded_job.reload }.to raise_error ActiveRecord::RecordNotFound
        expect { older_discarded_batch.reload }.to raise_error ActiveRecord::RecordNotFound
      end

      it "can destroy discarded jobs sooner than the others" do
        described_class.cleanup_preserved_jobs(older_than: 20.days, discarded_older_than: 10.days)

        expect { old_finished_job.reload }.not_to raise_error
        expect { old_batch.reload }.not_to raise_error
        expect { old_discarded_job.reload }.to raise_error ActiveRecord::RecordNotFound
        expect { old_discarded_batch.reload }.to raise_error ActiveRecord::RecordNotFound
      end

      it "uses the cleanup_discarded_jobs_before_seconds_ago configuration" do
        allow(described_class.configuration).to receive(:env).and_return ENV.to_hash.merge({ 'GOOD_JOB_CLEANUP_DISCARDED_JOBS_BEFORE_SECONDS_AGO' => 30.days.to_i.to_s })
        described_class.cleanup_preserved_jobs

        expect { old_discarded_job.reload }.not_to raise_error
        expect { older_discarded_job.reload }.to raise_error ActiveRecord::RecordNotFound
      end

      it "keeps every discarded job when cleanup_discarded_jobs? is false" do
        described_class.cleanup_preserved_jobs(include_discarded: false, discarded_older_than: 30.days)

        expect { older_discarded_job.reload }.not_to raise_error
        expect { older_discarded_batch.reload }.not_to raise_error
      end

      it "instruments the discarded retention period" do
        payloads = []
        callback = proc { |*args| payloads << args.last }

        ActiveSupport::Notifications.subscribed(callback, "cleanup_preserved_jobs.good_job") do
          described_class.cleanup_preserved_jobs(discarded_older_than: 30.days)
        end

        expect(payloads.first).to include(discarded_older_than: 30.days, discarded_timestamp: be_within(1.minute).of(30.days.ago))
      end
    end

    context "when retention is configured with the consolidated settings" do
      it "keeps discarded jobs forever when cleanup_discarded_jobs_after is false" do
        allow(described_class.configuration).to receive(:env).and_return ENV.to_hash.merge({ 'GOOD_JOB_CLEANUP_DISCARDED_JOBS_AFTER' => 'false' })
        described_class.cleanup_preserved_jobs

        expect { old_finished_job.reload }.to raise_error ActiveRecord::RecordNotFound
        expect { old_discarded_job.reload }.not_to raise_error
      end

      it "keeps succeeded jobs forever when cleanup_succeeded_jobs_after is false" do
        allow(described_class.configuration).to receive(:env).and_return ENV.to_hash.merge({ 'GOOD_JOB_CLEANUP_SUCCEEDED_JOBS_AFTER' => 'false', 'GOOD_JOB_CLEANUP_DISCARDED_JOBS_AFTER' => 1.day.to_i.to_s })
        described_class.cleanup_preserved_jobs

        expect { old_finished_job.reload }.not_to raise_error
        expect { old_batch.reload }.not_to raise_error
        expect { old_discarded_job.reload }.to raise_error ActiveRecord::RecordNotFound
      end

      it "keeps everything finished when both are false" do
        expect(described_class.cleanup_preserved_jobs(older_than: false, include_discarded: false)).to eq 0
        expect { old_finished_job.reload }.not_to raise_error
        expect { old_discarded_job.reload }.not_to raise_error
      end
    end

    context "when discarded jobs are kept by the deprecated cleanup_discarded_jobs setting" do
      let(:env) { { 'GOOD_JOB_CLEANUP_DISCARDED_JOBS' => 'false', 'GOOD_JOB_CLEANUP_DISCARDED_JOBS_BEFORE_SECONDS_AGO' => 30.days.to_i.to_s } }

      before { allow(described_class.configuration).to receive(:env).and_return ENV.to_hash.merge(env) }

      it "keeps them when only discarded_older_than is given" do
        described_class.cleanup_preserved_jobs(discarded_older_than: 1.day)
        expect { old_discarded_job.reload }.not_to raise_error
      end

      it "uses their retention period when include_discarded is true" do
        older_discarded_job = GoodJob::Job.create!(active_job_id: SecureRandom.uuid, finished_at: 40.days.ago, error: "Error")
        described_class.cleanup_preserved_jobs(include_discarded: true)

        expect { old_discarded_job.reload }.not_to raise_error
        expect { older_discarded_job.reload }.to raise_error ActiveRecord::RecordNotFound
      end
    end

    it "applies older_than to discarded jobs when only succeeded jobs are configured to be kept forever" do
      allow(described_class.configuration).to receive(:env).and_return ENV.to_hash.merge({ 'GOOD_JOB_CLEANUP_SUCCEEDED_JOBS_AFTER' => 'false' })
      described_class.cleanup_preserved_jobs
      expect { old_discarded_job.reload }.not_to raise_error

      described_class.cleanup_preserved_jobs(older_than: 1.day)
      expect { old_finished_job.reload }.to raise_error ActiveRecord::RecordNotFound
      expect { old_discarded_job.reload }.to raise_error ActiveRecord::RecordNotFound
    end

    it "keeps discarded jobs when discarded_older_than is false" do
      described_class.cleanup_preserved_jobs(discarded_older_than: false)
      expect { old_finished_job.reload }.to raise_error ActiveRecord::RecordNotFound
      expect { old_discarded_job.reload }.not_to raise_error
    end

    it "does not delete batches until their callbacks have finished" do
      old_batch.update!(finished_at: nil)
      described_class.cleanup_preserved_jobs
      expect { old_batch.reload }.not_to raise_error

      old_batch.update!(finished_at: 15.days.ago)
      described_class.cleanup_preserved_jobs
      expect { old_batch.reload }.to raise_error ActiveRecord::RecordNotFound
    end
  end

  describe '.perform_inline' do
    before do
      stub_const 'PERFORMED', []
      stub_const 'JobError', Class.new(StandardError)
      stub_const 'TestJob', (Class.new(ActiveJob::Base) do
        self.queue_adapter = GoodJob::Adapter.new(execution_mode: :external)

        def perform(succeed: true)
          PERFORMED << Time.current
          raise JobError unless succeed
        end
      end)
    end

    it 'executes performable jobs' do
      TestJob.perform_later
      TestJob.perform_later
      TestJob.set(wait: 1.minute).perform_later

      described_class.perform_inline
      expect(PERFORMED.size).to eq 2
    end

    it 'raises unhandled exceptions' do
      TestJob.perform_later(succeed: false)

      expect do
        described_class.perform_inline
      end.to raise_error JobError
    end

    it 'executes future scheduled jobs' do
      TestJob.set(wait: 5.minutes).perform_later

      expect(PERFORMED.size).to eq 0
      Timecop.travel(6.minutes.from_now) do
        described_class.perform_inline
      end
      expect(PERFORMED.size).to eq 1
    end

    it 'can accept a limit' do
      TestJob.perform_later
      TestJob.perform_later

      described_class.perform_inline(limit: 1)

      expect(PERFORMED.size).to eq 1
    end

    it 'interrupts continuable jobs when their queue is paused at a checkpoint' do
      skip "ActiveJob::Continuable is not available in this Rails version" unless defined?(ActiveJob::Continuable)
      skip "ActiveJob::Continuable does not pass the job to queue_adapter.stopping? in Rails 8.1 or below" if Rails.gem_version.release < Gem::Version.new("8.2.0")

      allow(described_class.configuration).to receive(:enable_pauses).and_return(true)
      continuable_events = []
      job_adapter = GoodJob::Adapter.new(execution_mode: :external)
      continuable_pause_job = stub_const('ContinuablePauseJob', Class.new(ActiveJob::Base) do
        include ActiveJob::Continuable

        self.queue_adapter = job_adapter
        self.resume_options = { wait: 0 }
        queue_as :pausable

        class << self
          attr_accessor :pause_once
        end
        self.pause_once = true

        define_method(:perform) do
          step :process do |step|
            continuable_events << :started
            if self.class.pause_once
              self.class.pause_once = false
              GoodJob::Setting.pause(queue: "pausable")
            end
            step.checkpoint!
            continuable_events << :completed
          end
        end
      end)

      continuable_pause_job.perform_later

      described_class.perform_inline

      job = GoodJob::Job.find_by(job_class: "ContinuablePauseJob")
      expect(continuable_events).to eq([:started])
      expect(job).to have_attributes(
        performed_at: be_blank,
        finished_at: be_blank
      )
      expect(job.serialized_params.dig("continuation", "current")).to eq(["process", nil])
      expect(GoodJob::Job.exclude_paused).not_to include(job)

      GoodJob::Setting.unpause(queue: "pausable")
      described_class.perform_inline

      expect(continuable_events).to eq([:started, :started, :completed])
      expect(job.reload).to have_attributes(
        finished_at: be_present,
        error: be_nil,
        error_event: nil
      )
    end
  end

  describe '#v4_ready?' do
    it "is true" do
      allow(described_class.deprecator).to receive(:warn)
      expect(described_class.v4_ready?).to eq true
      expect(described_class.deprecator).to have_received(:warn)
    end
  end

  describe '.pause, .unpause, and .paused?' do
    it 'can pause and unpause jobs' do
      expect(described_class.paused?(queue: 'default')).to be false
      expect(described_class.paused).to eq({ queues: [], job_classes: [], labels: [] })

      described_class.pause(queue: 'default')
      described_class.pause(job_class: 'MyJob')
      expect(described_class.paused?(queue: 'default')).to be true
      expect(described_class.paused).to eq({ queues: ['default'], job_classes: ['MyJob'], labels: [] })

      described_class.unpause(queue: 'default')
      expect(described_class.paused?(queue: 'default')).to be false
      expect(described_class.paused).to eq({ queues: [], job_classes: ['MyJob'], labels: [] })

      described_class.unpause(job_class: 'MyJob')
      expect(described_class.paused).to eq({ queues: [], job_classes: [], labels: [] })
    end

    it 'can check an Active Job pause reason' do
      active_job = instance_double(ActiveJob::Base)
      allow(GoodJob::Setting).to receive(:paused?)
        .with(active_job: active_job, queue: nil, job_class: nil, label: nil)
        .and_return(:queue_name_paused)

      expect(described_class.paused?(active_job: active_job)).to eq(:queue_name_paused)
    end
  end

  describe '.cli?' do
    it 'returns true when in a CLI environment' do
      allow(GoodJob::CLI).to receive(:within_exe?).and_return(false)
      expect(described_class.cli?).to be false

      allow(GoodJob::CLI).to receive(:within_exe?).and_return(true)
      expect(described_class.cli?).to be true
    end
  end

  describe '._shutdown_all' do
    def executable_double(calls, name, &on_call)
      double(name).tap do |executable| # rubocop:disable RSpec/VerifiedDoubles
        %i[shutdown restart].each do |method_name|
          allow(executable).to receive(method_name) do |timeout:|
            calls << [name, method_name, timeout]
            on_call&.call(method_name, timeout)
          end
        end
      end
    end

    context 'when restarting with a positive timeout' do
      it 'begins shutting down every executable before restarting any of them' do
        calls = []
        executables = [executable_double(calls, :first), executable_double(calls, :second)]

        described_class._shutdown_all(executables, :restart, timeout: 5)

        expect(calls.map { |name, method_name, _| [name, method_name] }).to eq [
          %i[first shutdown],
          %i[second shutdown],
          %i[first restart],
          %i[second restart],
        ]
        expect(calls.first(2).map(&:last)).to eq [nil, nil]
      end

      it 'restarts each executable with the time remaining before a shared deadline' do
        calls = []
        now = Time.current
        allow(Time).to receive(:current) { now }
        slow = executable_double(calls, :slow) { |method_name, _| now += 3 if method_name == :restart }
        fast = executable_double(calls, :fast)

        described_class._shutdown_all([slow, fast], :restart, timeout: 5)

        restart_timeouts = calls.select { |_, method_name, _| method_name == :restart }.map(&:last)
        expect(restart_timeouts).to eq [5, 2]
      end

      it 'does not pass a negative timeout once the deadline has passed' do
        calls = []
        now = Time.current
        allow(Time).to receive(:current) { now }
        slow = executable_double(calls, :slow) { |method_name, _| now += 10 if method_name == :restart }
        fast = executable_double(calls, :fast)

        described_class._shutdown_all([slow, fast], :restart, timeout: 5)

        expect(calls.last).to eq [:fast, :restart, 0]
      end
    end

    context 'when restarting with a non-positive timeout' do
      it 'restarts each executable once with that timeout' do
        calls = []
        executables = [executable_double(calls, :first), executable_double(calls, :second)]

        described_class._shutdown_all(executables, :restart, timeout: -1)

        expect(calls).to eq [[:first, :restart, -1], [:second, :restart, -1]]
      end
    end
  end
end
