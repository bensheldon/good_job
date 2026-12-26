# frozen_string_literal: true

require 'rails_helper'

RSpec.describe GoodJob::Adapter do
  let(:adapter) { described_class.new(execution_mode: :external) }
  let(:active_job) { instance_double(ActiveJob::Base) }
  let(:good_job) { instance_double(GoodJob::Job, queue_name: 'default', scheduled_at: nil, job_state: { queue_name: 'default' }) }

  before do
    GoodJob.configuration.instance_variable_set(:@_in_webserver, nil)
  end

  describe '#initialize' do
    it 'uses the global configuration value' do
      allow(GoodJob.configuration).to receive(:execution_mode).and_return(:external)
      adapter = described_class.new
      expect(adapter.execution_mode).to eq(:external)
    end

    it 'guards against improper execution modes' do
      expect do
        described_class.new(execution_mode: :blarg)
      end.to raise_error ArgumentError
    end
  end

  describe '#enqueue' do
    it 'sets default values' do
      active_job = ExampleJob.new
      adapter.enqueue(active_job)

      expect(GoodJob::Job.last).to have_attributes(
        queue_name: 'default',
        priority: 0,
        scheduled_at: be_within(1.second).of(Time.current)
      )
    end

    it 'calls GoodJob::Job.enqueue with parameters' do
      allow(GoodJob::Job).to receive(:enqueue).and_return(good_job)

      adapter.enqueue(active_job)

      expect(GoodJob::Job).to have_received(:enqueue).with(
        active_job,
        scheduled_at: nil
      )
    end

    context 'when inline' do
      let(:adapter) { described_class.new(execution_mode: :inline) }

      before do
        stub_const 'PERFORMED', []
        stub_const 'JobError', Class.new(StandardError)
        stub_const 'TestJob', (Class.new(ActiveJob::Base) do
          def perform(succeed: true)
            PERFORMED << Time.current

            raise JobError unless succeed
          end
        end)
      end

      it 'executes the job immediately' do
        adapter.enqueue(TestJob.new(succeed: true))
        expect(PERFORMED.size).to eq 1
      end

      it "raises unhandled exceptions" do
        expect do
          adapter.enqueue(TestJob.new(succeed: false))
        end.to raise_error(JobError)

        expect(PERFORMED.size).to eq 1
      end

      it 'does not execute future scheduled jobs' do
        adapter.enqueue_at(TestJob.new, 1.minute.from_now.to_f)
        expect(PERFORMED.size).to eq 0
        expect(GoodJob::Job.count).to eq 1
      end
    end

    context 'when async' do
      it 'triggers the capsule and the notifier' do
        allow(GoodJob::Job).to receive(:enqueue).and_return(good_job)
        allow(GoodJob::Notifier).to receive(:notify)

        capsule = instance_double(GoodJob::Capsule, start: nil, create_thread: nil, "lower_thread_priority=": nil)
        allow(GoodJob).to receive(:capsule).and_return(capsule)
        allow(capsule).to receive(:start)

        adapter = described_class.new(execution_mode: :async_all)
        adapter.enqueue(active_job)

        expect(capsule).to have_received(:start)
        expect(capsule).to have_received(:create_thread)
        expect(GoodJob::Notifier).to have_received(:notify).with({ queue_name: 'default' })
      end

      it 'lowers the thread priority of the capsule' do
        capsule = instance_double(GoodJob::Capsule, start: nil, create_thread: nil, "lower_thread_priority=": nil)
        allow(GoodJob).to receive(:capsule).and_return(capsule)
        allow(capsule).to receive(:start)

        described_class.new(execution_mode: :async_all)

        expect(capsule).to have_received(:lower_thread_priority=).with(true)
      end
    end
  end

  describe '._immediate_enqueue' do
    before do
      ActiveJob::Base.queue_adapter = described_class.new(execution_mode: :external)
      stub_const 'ENQUEUE_CALLBACKS', []
      stub_const 'ImmediateTestJob', (Class.new(ActiveJob::Base) do
        before_enqueue { |job| throw :abort if job.arguments.first == :abort }
        around_enqueue do |job, block|
          ENQUEUE_CALLBACKS << job.arguments.first
          block.call
        end
        def perform(*)
        end
      end)
    end

    shared_examples 'an immediate enqueue' do
      it 'inserts the job inside the transaction with its queue and priority, running enqueue callbacks' do
        GoodJob::Job.transaction do
          expect(described_class._immediate_enqueue(ImmediateTestJob.new(:ok), queue: 'callbacks', priority: 7)).to be_a ImmediateTestJob
          expect(GoodJob::Job.where(job_class: 'ImmediateTestJob').pluck(:queue_name, :priority)).to eq [['callbacks', 7]]
        end
        expect(ENQUEUE_CALLBACKS).to eq [:ok]
      end

      it 'treats nil queue and priority like set(...).perform_later does' do
        described_class._immediate_enqueue(ImmediateTestJob.new(:ok), queue: nil, priority: nil)
        ImmediateTestJob.set(queue: nil, priority: nil).perform_later(:ok)
        rows = GoodJob::Job.where(job_class: 'ImmediateTestJob').pluck(:queue_name, :priority)
        expect(rows.size).to eq 2
        expect(rows.uniq.size).to eq 1
      end

      it 'returns false and inserts nothing when an enqueue callback aborts' do
        GoodJob::Job.transaction do
          expect(described_class._immediate_enqueue(ImmediateTestJob.new(:abort))).to be false
        end
        expect(GoodJob::Job.where(job_class: 'ImmediateTestJob').count).to eq 0
      end
    end

    context 'when the job class does not enqueue after transaction commit' do
      it_behaves_like 'an immediate enqueue'
    end

    context 'when the job class enqueues after transaction commit', skip: !ActiveRecord.respond_to?(:after_all_transactions_commit) do
      before { ImmediateTestJob.enqueue_after_transaction_commit = Rails.gem_version < Gem::Version.new('8.0.0.alpha') ? :always : true }

      it_behaves_like 'an immediate enqueue'
    end
  end

  describe '#enqueue_at' do
    it 'calls GoodJob::Job.enqueue with parameters' do
      allow(GoodJob::Job).to receive(:enqueue).and_return(good_job)

      scheduled_at = 1.minute.from_now

      adapter.enqueue_at(active_job, scheduled_at.to_i)

      expect(GoodJob::Job).to have_received(:enqueue).with(
        active_job,
        scheduled_at: scheduled_at.change(usec: 0)
      )
    end

    it 'sets default values' do
      active_job = ExampleJob.new
      adapter.enqueue_at(active_job, nil)

      expect(GoodJob::Job.last).to have_attributes(
        queue_name: 'default',
        priority: 0,
        scheduled_at: be_within(1.second).of(Time.current)
      )
    end
  end

  describe '#enqueue_all' do
    before do
      allow(GoodJob::Notifier).to receive(:notify)
    end

    it 'enqueues multiple active jobs, returns the number of jobs enqueued, and sets provider_job_id' do
      active_jobs = [ExampleJob.new, ExampleJob.new]
      result = adapter.enqueue_all(active_jobs)
      expect(result).to eq 2

      provider_job_ids = active_jobs.map(&:provider_job_id)
      expect(provider_job_ids).to all be_present
    end

    it 'enqueues queue_name, scheduled_at, priority' do
      active_job = ExampleJob.new
      active_job.queue_name = 'elephant'
      active_job.priority = -55
      active_job.scheduled_at = 10.minutes.from_now

      adapter.enqueue_all([active_job])

      expect(GoodJob::Job.last).to have_attributes(
        queue_name: 'elephant',
        priority: -55,
        scheduled_at: be_within(1).of(10.minutes.from_now)
      )
      expect(GoodJob::Notifier).to have_received(:notify).with({
                                                                 queue_name: 'elephant',
                                                                 count: 1,
                                                                 scheduled_at: within(1).of(10.minutes.from_now),
                                                               })
    end

    it 'sets default values' do
      active_job = ExampleJob.new
      adapter.enqueue_all([active_job])

      expect(GoodJob::Job.last).to have_attributes(
        queue_name: 'default',
        priority: 0,
        scheduled_at: be_within(1.second).of(Time.current)
      )

      expect(GoodJob::Notifier).to have_received(:notify).with({
                                                                 queue_name: 'default',
                                                                 count: 1,
                                                                 scheduled_at: within(1).of(Time.current),
                                                               })
    end

    context 'when a job fails to enqueue' do
      it 'does not set a provider_job_id' do
        allow(GoodJob::Job).to receive(:insert_all).and_wrap_original do |original_method, *args|
          attributes, kwargs = *args
          original_method.call(attributes[0, 1], **kwargs) #  pretend only the first item is successfully inserted
        end

        active_jobs = [ExampleJob.new, ExampleJob.new]
        result = adapter.enqueue_all(active_jobs)
        expect(result).to eq 1

        expect(active_jobs.map(&:provider_job_id)).to eq [active_jobs.first.provider_job_id, nil]
        expect(GoodJob::Notifier).to have_received(:notify).once.with({ queue_name: 'default', count: 1, scheduled_at: within(1).of(Time.current) })
      end

      it 'sets successfully_enqueued, if Rails supports it' do
        allow(GoodJob::Job).to receive(:insert_all).and_wrap_original do |original_method, *args|
          attributes, kwargs = *args
          original_method.call(attributes[0, 1], **kwargs) #  pretend only the first item is successfully inserted
        end

        active_jobs = [ExampleJob.new, ExampleJob.new]
        result = adapter.enqueue_all(active_jobs)
        expect(result).to eq 1

        expect(active_jobs.map(&:successfully_enqueued?)).to eq [true, false] if ActiveJob::Base.method_defined?(:successfully_enqueued?)
      end
    end

    context 'when not on the main Ractor' do
      before do
        allow(GoodJob::Ractors).to receive(:main?).and_return(false)
        allow(GoodJob::Job).to receive(:insert_all)
      end

      it 'inserts jobs individually' do
        active_jobs = [ExampleJob.new, ExampleJob.new]
        result = adapter.enqueue_all(active_jobs)

        expect(result).to eq 2
        expect(GoodJob::Job).not_to have_received(:insert_all)
        expect(active_jobs.map(&:provider_job_id)).to all be_present
        expect(GoodJob::Job.where(active_job_id: active_jobs.map(&:job_id)).count).to eq 2
      end

      it 'skips jobs that were already enqueued' do
        existing_job = ExampleJob.new
        adapter.enqueue_all([existing_job])
        new_job = ExampleJob.new
        duplicate_job = ExampleJob.deserialize(existing_job.serialize)

        result = adapter.enqueue_all([duplicate_job, new_job])

        expect(result).to eq 1
        expect(new_job.provider_job_id).to be_present
      end
    end

    context 'when the adapter is inline' do
      let(:adapter) { described_class.new(execution_mode: :inline) }

      before do
        stub_const 'PERFORMED', []
        stub_const 'SuccessJob', (Class.new(ActiveJob::Base) do
          def perform
            raise "Not advisory locked" unless GoodJob::Job.find(provider_job_id).advisory_locked?

            PERFORMED << Time.current
          end
        end)

        stub_const 'ErrorJob', (Class.new(ActiveJob::Base) do
          def perform
            raise "Not advisory locked" unless GoodJob::Job.find(provider_job_id).advisory_locked?

            PERFORMED << Time.current
            raise TestJob::Error, "Error"
          end
        end)
        stub_const 'TestJob::Error', Class.new(StandardError)
      end

      it 'executes the jobs immediately' do
        active_jobs = [SuccessJob.new, SuccessJob.new]
        result = adapter.enqueue_all(active_jobs)
        expect(result).to eq 2
        expect(PERFORMED.size).to eq 2
      end

      it 'raises an exception when the job errors' do
        active_jobs = [ErrorJob.new, SuccessJob.new]
        expect do
          adapter.enqueue_all(active_jobs)
        end.to raise_error(TestJob::Error)

        expect(PERFORMED.size).to eq 1
      end

      it 'does not execute future scheduled jobs' do
        allow(GoodJob::Notifier).to receive(:notify)
        scheduled_at = 1.minute.from_now
        future_job = SuccessJob.new.tap { |job| job.scheduled_at = scheduled_at }

        adapter.enqueue_all([SuccessJob.new, future_job])
        expect(PERFORMED.size).to eq 1
        expect(GoodJob::Notifier).to have_received(:notify).once
        expect(GoodJob::Notifier).to have_received(:notify).with(queue_name: 'default', count: 1, scheduled_at: within(1).of(scheduled_at))
      end
    end
  end

  describe '#shutdown' do
    it 'is callable' do
      expect { adapter.shutdown }.not_to raise_error
    end
  end

  describe '#async_started?' do
    it 'uses GoodJob.capsule when no capsule is given' do
      adapter = described_class.new(execution_mode: :external)
      capsule = GoodJob::Capsule.new(configuration: GoodJob::Configuration.new({ queues: 'mice:1', poll_interval: -1 }))
      GoodJob.capsule = capsule

      expect { capsule.start }.to change(adapter, :async_started?).from(false).to(true)
      expect { adapter.shutdown }.to change(capsule, :shutdown?).from(false).to(true)
    end

    it 'uses its own capsule when given' do
      capsule = GoodJob::Capsule.new(configuration: GoodJob::Configuration.new({ queues: 'mice:1', poll_interval: -1 }))
      adapter = described_class.new(execution_mode: :external, _capsule: capsule)

      expect { capsule.start }.to change(adapter, :async_started?).from(false).to(true)
      expect(GoodJob.capsule).not_to be_running
      adapter.shutdown
    end
  end

  describe '.prune' do
    it 'removes adapters once Rails has initialized' do
      adapter
      expect(described_class.instances).to include(adapter)

      described_class.prune
      expect(described_class.instances).not_to include(adapter)
    end

    it 'retains adapters until Rails has initialized so they can be started' do
      allow(GoodJob).to receive(:async_ready?).and_return(false)
      adapter

      described_class.prune
      expect(described_class.instances).to include(adapter)
      described_class.instances.delete(adapter)
    end
  end

  describe '#stopping?' do
    it 'is callable without a job argument for Rails <= 8.1 compatibility' do
      expect { adapter.stopping? }.not_to raise_error
    end

    it 'returns :stopping when the current thread is shutting down' do
      allow(GoodJob).to receive(:current_thread_shutting_down?).and_return(true)

      expect(adapter.stopping?).to eq(:stopping)
    end

    it 'returns :force_discarded when the current GoodJob job is finished' do
      GoodJob::CurrentThread.within do |current_thread|
        current_thread.job = GoodJob::Job.new(finished_at: Time.current)

        expect(adapter.stopping?).to eq(:force_discarded)
      end
    end

    it 'does not query the database when no GoodJob job is performing' do
      queries = []
      ActiveSupport::Notifications.subscribed(->(*_args, payload) { queries << payload[:sql] }, 'sql.active_record') do
        expect(adapter.stopping?).to be false
      end

      expect(queries).to be_empty
    end

    context 'when a performing job is force discarded through another connection' do
      let(:started) { Concurrent::Event.new }
      let(:discarded) { Concurrent::Event.new }
      let(:results) { Concurrent::Array.new }

      # Performs the next job in another thread, and force discards it while it is performing.
      def force_discard_while_performing(active_job, lock_strategy: :advisory)
        performing = rails_promise do
          GoodJob::Job.perform_with_lock(lock_id: SecureRandom.uuid, lock_strategy: lock_strategy)
        end
        expect(started.wait(10)).to be true

        GoodJob::Job.find(active_job.job_id).force_discard_job("Discarded in test")
        discarded.set
        performing.value!
      ensure
        discarded.set
        performing&.wait(10)
      end

      GoodJob::Configuration::LOCK_STRATEGIES.each do |lock_strategy|
        it "returns :force_discarded with the #{lock_strategy} lock strategy" do
          stub_const('TestJob', Class.new(ActiveJob::Base)).class_exec(adapter, started, discarded, results) do |job_adapter, started, discarded, results|
            self.queue_adapter = job_adapter

            define_method(:perform) do
              results << queue_adapter.stopping?
              started.set
              discarded.wait(10)
              results << queue_adapter.stopping?
            end
          end
          allow(GoodJob.configuration).to receive(:lock_strategy).and_return(lock_strategy)

          force_discard_while_performing(TestJob.perform_later, lock_strategy: lock_strategy)

          expect(results).to eq [false, :force_discarded]
        end
      end

      it 'uses one query that bypasses the query cache, including in an open transaction' do
        queries = Concurrent::Array.new
        stub_const('TestJob', Class.new(ActiveJob::Base)).class_exec(adapter, started, discarded, results, queries) do |job_adapter, started, discarded, results, queries|
          self.queue_adapter = job_adapter

          define_method(:perform) do
            GoodJob::Job.cache do
              GoodJob::Job.transaction do
                results << queue_adapter.stopping?
                started.set
                discarded.wait(10)

                thread = Thread.current
                subscriber = ->(*_args, payload) { queries << payload if Thread.current == thread && payload[:name] != 'SCHEMA' }
                ActiveSupport::Notifications.subscribed(subscriber, 'sql.active_record') do
                  results << queue_adapter.stopping?
                end
              end
            end
          end
        end

        force_discard_while_performing(TestJob.perform_later)

        expect(results).to eq [false, :force_discarded]
        expect(queries.size).to eq 1
        expect(queries.first[:cached]).to be_blank
      end

      it 'interrupts a continuable job at its next checkpoint without resuming it' do
        skip "ActiveJob::Continuable is not available in this Rails version" unless defined?(ActiveJob::Continuable)

        stub_const('TestJob', Class.new(ActiveJob::Base)).class_exec(adapter, started, discarded, results) do |job_adapter, started, discarded, results|
          include ActiveJob::Continuable

          self.queue_adapter = job_adapter
          self.resume_options = { wait: 0 }

          define_method(:perform) do
            step :process do |step|
              results << :started
              started.set
              discarded.wait(10)
              step.checkpoint!
              results << :completed
            end
          end
        end
        active_job = TestJob.perform_later

        force_discard_while_performing(active_job)
        GoodJob.perform_inline

        expect(results).to eq [:started]
        expect(GoodJob::Job.find(active_job.job_id)).to have_attributes(
          status: :discarded,
          error: "GoodJob::Job::DiscardJobError: Discarded in test",
          error_event: "discarded"
        )
      end
    end

    context 'with pauses enabled' do
      before do
        allow(GoodJob.configuration).to receive(:enable_pauses).and_return(true)
      end

      it 'delegates pause evaluation to the settings store when a job argument is provided' do
        allow(GoodJob::Setting).to receive(:paused?).with(active_job: active_job).and_return(:queue_name_paused)

        expect(adapter.stopping?(active_job)).to eq(:queue_name_paused)
      end

      it 'returns false when Rails does not provide an Active Job argument' do
        GoodJob::Setting.pause(queue: "critical")
        allow(GoodJob::Setting).to receive(:paused?).and_call_original

        expect(adapter.stopping?).to be false
        expect(GoodJob::Setting).not_to have_received(:paused?)
      end
    end

    it 'ignores pauses when pauses are disabled' do
      allow(GoodJob.configuration).to receive(:enable_pauses).and_return(false)
      GoodJob::Setting.pause(queue: "default")
      allow(GoodJob::Setting).to receive(:paused?).and_call_original

      expect(adapter.stopping?(active_job)).to be false
      expect(GoodJob::Setting).not_to have_received(:paused?)
    end
  end

  describe '#execute_async?' do
    context 'when execution mode async_all' do
      let(:adapter) { described_class.new(execution_mode: :async_all) }

      it 'returns true' do
        expect(adapter.execute_async?).to be true
      end
    end

    context 'when execution mode async' do
      let(:adapter) { described_class.new(execution_mode: :async) }

      context 'when Rails::Server is defined' do
        before do
          stub_const("Rails::Server", Class.new)
        end

        it 'returns true' do
          expect(adapter.execute_async?).to be true
          expect(adapter.execute_externally?).to be false
        end
      end

      context 'when Rails::Server is not defined' do
        before do
          hide_const("Rails::Server")
        end

        it 'returns false' do
          expect(adapter.execute_async?).to be false
          expect(adapter.execute_externally?).to be true
        end
      end
    end

    context 'when execution mode async_server' do
      let(:adapter) { described_class.new(execution_mode: :async_server) }

      before do
        capsule = instance_double(GoodJob::Capsule, start: nil, create_thread: nil)
        allow(GoodJob::Capsule).to receive(:new).and_return(capsule)
      end

      context 'when Rails::Server is defined' do
        before do
          stub_const("Rails::Server", Class.new)
        end

        it 'returns true' do
          expect(adapter.execute_async?).to be true
          expect(adapter.execute_externally?).to be false
        end
      end

      context 'when Rails::Server is not defined' do
        before do
          hide_const("Rails::Server")
        end

        it 'returns false' do
          expect(adapter.execute_async?).to be false
          expect(adapter.execute_externally?).to be true
        end
      end
    end
  end
end
