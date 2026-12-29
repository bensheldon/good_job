# frozen_string_literal: true

require 'rails_helper'

RSpec.describe 'Batches' do
  let(:adapter) { GoodJob::Adapter.new(execution_mode: :external) }

  before do
    ActiveJob::Base.queue_adapter = adapter
    GoodJob.preserve_job_records = true

    stub_const 'ExpectedError', Class.new(StandardError)
    stub_const 'TestJob', (Class.new(ActiveJob::Base) do
      retry_on(ExpectedError, wait: 0, attempts: 2) { nil }

      def perform(error: false)
        raise ExpectedError if error
      end
    end)

    stub_const 'BatchCallbackJob', (Class.new(ActiveJob::Base) do
      def perform(batch, options)
        # nil
      end
    end)
  end

  describe 'simple batching' do
    it 'assigns a batch_id to all jobs in the batch' do
      active_job = nil
      batch = GoodJob::Batch.enqueue do
        active_job = TestJob.perform_later
      end

      good_job = GoodJob::Job.find_by(active_job_id: active_job.job_id)
      expect(good_job.batch_id).to eq batch.id
    end

    it 'can preserve only jobs that belong to a batch' do
      TestJob.include GoodJob::ActiveJobExtensions::Batches
      GoodJob.preserve_job_records = ->(job, _error, _event) { job.batch.present? }
      standalone = TestJob.perform_later
      batch = GoodJob::Batch.enqueue { TestJob.perform_later }

      GoodJob.perform_inline

      expect(batch.reload).to be_finished
      expect(GoodJob::Job.where(batch_id: batch.id).finished.count).to eq 1
      expect(GoodJob::Job.exists?(standalone.job_id)).to be false
    end

    it 'finishes the original batch when its last job moves itself to another batch while performing' do
      other_batch = GoodJob::Batch.new
      other_batch.save
      stub_const 'MovingJob', (Class.new(ActiveJob::Base) do
        def perform(other_batch)
          other_batch.add(self)
        end
      end)
      batch = GoodJob::Batch.enqueue(on_success: "BatchCallbackJob", on_finish: "BatchCallbackJob") { MovingJob.perform_later(other_batch) }

      # Perform only the batched job, leaving the callback jobs pending.
      GoodJob.perform_inline(limit: 1)

      expect(GoodJob::Job.where(batch_id: batch.id)).to be_empty
      expect(GoodJob::Job.where(batch_id: other_batch.id).count).to eq 1
      expect(batch.reload).to be_jobs_finished
      expect(GoodJob::Job.where(batch_callback_id: batch.id, job_class: 'BatchCallbackJob', finished_at: nil).count).to eq 2

      GoodJob.perform_inline

      expect(batch.reload).to be_finished
    end

    it 'finishes the original batch when its last unfinished job is moved to another batch by another job' do
      other_batch = GoodJob::Batch.new
      other_batch.save
      batch = GoodJob::Batch.new(on_success: "BatchCallbackJob")
      scheduled_job = nil
      batch.enqueue { scheduled_job = TestJob.set(wait: 1.hour).perform_later }

      other_batch.add(scheduled_job)

      expect(batch.reload).to be_jobs_finished
      expect(GoodJob::Job.where(batch_callback_id: batch.id, job_class: 'BatchCallbackJob').count).to eq 1
    end

    it 'supports perform_all_later', skip: !ActiveJob.respond_to?(:perform_all_later) do
      batch = GoodJob::Batch.enqueue do
        ActiveJob.perform_all_later([TestJob.new, TestJob.new])
      end

      expect(batch.active_jobs.count).to eq 2
    end

    context 'when all jobs complete successfully' do
      it 'has success status' do
        batch = GoodJob::Batch.enqueue do
          TestJob.perform_later
        end

        expect(batch.finished_at).to be_nil
        expect(batch).to be_enqueued

        GoodJob.perform_inline

        batch.reload
        expect(batch).to be_finished
        expect(batch).to be_succeeded

        expect(batch.finished_at).to be_within(1.second).of(Time.current)
        expect(batch.discarded_at).to be_nil
      end
    end

    context 'when a job is discarded' do
      it "has a failure status" do
        batch = GoodJob::Batch.enqueue do
          TestJob.perform_later(error: true)
        end

        GoodJob.perform_inline

        batch.reload
        expect(batch).to be_finished
        expect(batch).to be_discarded

        expect(batch.finished_at).to be_within(1.second).of(Time.current)
        expect(batch.discarded_at).to be_within(1.second).of(Time.current)
      end
    end

    context 'when there is a callback' do
      it 'calls the callback with a batch' do
        batch = GoodJob::Batch.enqueue(description: "foobar", on_finish: "BatchCallbackJob", foo: "bar") do
          TestJob.perform_later
        end

        expect(batch.description).to eq "foobar"
        expect(batch.properties).to eq({ foo: "bar" })

        GoodJob.perform_inline

        last_job = GoodJob::Job.order(:created_at).last
        expect(last_job).to have_attributes(job_class: 'BatchCallbackJob')
        expect(last_job.error).to be_nil
      end
    end
  end

  describe 'complex batching' do
    it 'can be used as instance object' do
      batch = GoodJob::Batch.new
      batch.on_finish = "BatchCallbackJob"
      batch.callback_queue_name = "custom_queue"
      batch.callback_priority = 10

      expect(batch).not_to be_persisted
      expect(batch).not_to be_enqueued

      # addr jobs to the batch
      batch.add do
        TestJob.perform_later
      end

      expect(batch).to be_persisted
      expect(batch).not_to be_enqueued

      # it's ok for the jobs to already be run; this is heavily asynchronous
      GoodJob.perform_inline

      batch.enqueue
      expect(batch.enqueued_at).to be_within(1.second).of(Time.current)

      GoodJob.perform_inline("custom_queue") # for the callback job

      callback_job = GoodJob::Job.order(:created_at).last
      expect(callback_job).to have_attributes(
        batch_callback_id: batch.id,
        job_class: 'BatchCallbackJob',
        priority: 10,
        queue_name: "custom_queue"
      )
    end
  end

  context 'when running inline' do
    let(:adapter) { GoodJob::Adapter.new(execution_mode: :inline) }

    before do
      stub_const 'RecursiveJob', (Class.new(ActiveJob::Base) do
        def perform(recurse)
          RecursiveJob.perform_later(false) if recurse
        end
      end)
    end

    it 'does not unintentionally add sub-enqueued job to the batch' do
      batch = GoodJob::Batch.enqueue do
        RecursiveJob.perform_later(true)
      end

      expect(GoodJob::Job.count).to eq 2
      expect(batch.active_jobs.count).to eq 1
    end
  end

  describe 'complex recursive batching' do
    let(:adapter) { GoodJob::Adapter.new(execution_mode: :inline) }

    before do
      stub_const 'DONE', Concurrent::AtomicBoolean.new(false)
      stub_const 'SimpleJob', (Class.new(ActiveJob::Base) do
        def perform
        end
      end)
      stub_const 'MyBatchJob', (Class.new(ActiveJob::Base) do
        def perform(batch, _options = {})
          case batch.properties[:stage]
          when 1
            batch.enqueue(stage: 2) do
              3.times { SimpleJob.perform_later }
            end
          when 2
            batch.enqueue(stage: 3) do
              7.times { SimpleJob.perform_later }
            end
          else
            DONE.make_true
          end
        end
      end)
    end

    it 'can enqueue multiple jobs' do
      batch = GoodJob::Batch.enqueue(on_finish: "MyBatchJob", stage: 1)
      GoodJob.perform_inline

      expect(DONE.value).to be true
      expect(batch.active_jobs.count).to eq 10
      expect(batch.callback_active_jobs.count).to eq 3
    end
  end

  describe 'all callbacks are called and retryable' do
    before do
      stub_const 'RetryableError', Class.new(StandardError)
      stub_const 'DiscardableError', Class.new(StandardError)
      stub_const 'TestJob', (Class.new(ActiveJob::Base) do
        def perform(*args, **kwargs)
        end
      end)
      stub_const 'DiscardedJob', (Class.new(ActiveJob::Base) do
        discard_on 'DiscardableError'

        def perform(*_args, **_kwargs)
          raise DiscardableError
        end
      end)
      stub_const 'RetriedJob', (Class.new(ActiveJob::Base) do
        retry_on 'RetryableError', wait: 0, attempts: 2

        def perform(*_args, **_kwargs)
          raise RetryableError if executions == 1
        end
      end)
    end

    it 'calls discard callbacks' do
      batch = GoodJob::Batch.enqueue(on_finish: "RetriedJob", on_success: "RetriedJob", on_discard: "RetriedJob", user: 'Alice') do
        DiscardedJob.perform_later
      end
      GoodJob.perform_inline

      expect(GoodJob::Job.count).to eq 3
      expect(GoodJob::Execution.count).to eq 5
      expect(GoodJob::Job.where(batch_id: batch.id).count).to eq 1
      expect(GoodJob::Job.where(batch_callback_id: batch.id).count).to eq 2

      callback_arguments = GoodJob::Job.where(batch_callback_id: batch.id).map { |job| job.active_job.arguments.second }
      expect(callback_arguments).to contain_exactly({ event: :discard }, { event: :finish })
    end

    it 'calls success callbacks' do
      batch = GoodJob::Batch.enqueue(on_finish: "RetriedJob", on_success: "RetriedJob", on_discard: "RetriedJob", user: 'Alice') do
        TestJob.perform_later
      end
      GoodJob.perform_inline

      expect(GoodJob::Job.count).to eq 3
      expect(GoodJob::Execution.count).to eq 5
      expect(GoodJob::Job.where(batch_id: batch.id).count).to eq 1
      expect(GoodJob::Job.where(batch_callback_id: batch.id).count).to eq 2

      callback_arguments = GoodJob::Job.where(batch_callback_id: batch.id).map { |job| job.active_job.arguments.second }
      expect(callback_arguments).to contain_exactly({ event: :success }, { event: :finish })
    end
  end

  describe 'aggressive async batching' do
    it 'can execute multiple jobs' do
      allow(GoodJob.configuration).to receive(:max_threads).and_return(15)
      capsule = GoodJob::Capsule.new(configuration: GoodJob.configuration)
      adapter = GoodJob::Adapter.new(execution_mode: :async_all, _capsule: capsule)

      ActiveJob::Base.queue_adapter = adapter
      expect(ActiveJob::Base.queue_adapter.execute_async?).to be true

      stub_const 'TestJob', (Class.new(ActiveJob::Base) do
        retry_on('ExpectedError', wait: 0, attempts: 2) { nil }

        def perform(id)
          sleep(1)
          raise ExpectedError if rand(10) == 1
          raise ExpectedError if id == 25
        end
      end)

      batch = GoodJob::Batch.new
      batch.on_discard = "BatchCallbackJob"
      batch.on_finish = "BatchCallbackJob"
      batch.enqueue do
        50.times { |i| TestJob.perform_later(i) }
      end

      # 50 jobs plus the discard and finish callbacks. Under a loaded database this can take
      # much longer than usual; only fail if jobs stop being finished.
      wait_while_progressing(progress: -> { GoodJob::Job.finished.count }) do
        expect(GoodJob::Job.finished.count).to eq 52
      end
      capsule.shutdown(timeout: -1)

      expect(GoodJob::Job.where(batch_id: batch.id).count).to eq 50
      expect(batch.reload).to be_finished
      expect(batch).to be_discarded
      callback_arguments = GoodJob::Job.where(batch_callback_id: batch.id).map { |job| job.active_job.arguments.second }
      expect(callback_arguments).to contain_exactly({ event: :discard }, { event: :finish })
    end
  end

  describe 'job that errors once then succeeds' do
    before do
      stub_const "TestJob", (Class.new(ActiveJob::Base) do
        retry_on StandardError, wait: 0, attempts: Float::INFINITY

        def perform
          raise 'failing' if executions < 2
        end
      end)

      stub_const "TestJob::SuccessCallbackJob", (Class.new(ActiveJob::Base) do
        def perform(_batch, _params)
          nil
        end
      end)

      stub_const "TestJob::DiscardCallbackJob", (Class.new(ActiveJob::Base) do
        def perform(_batch, _params)
          nil
        end
      end)
    end

    it 'calls the success callbacks' do
      batch = GoodJob::Batch.new
      batch.on_success = 'TestJob::SuccessCallbackJob'
      batch.on_discard = 'TestJob::DiscardCallbackJob'
      batch.add do
        TestJob.perform_later
      end
      batch.enqueue

      GoodJob.perform_inline

      batch.reload
      expect(batch).to be_succeeded
      expect(batch).to be_jobs_finished
      expect(batch.callback_active_jobs.count).to eq 1
      expect(batch.callback_active_jobs.first).to be_a TestJob::SuccessCallbackJob
      expect(batch.finished_at).to be_present

      job, callback_job = GoodJob::Job.order(:created_at).to_a
      expect(job.status).to eq :succeeded
      expect(job.performed_at).to be_present
      expect(job.finished_at).to be_present

      job_executions = job.executions.order(:created_at).to_a
      expect(job_executions.size).to eq 2
      expect(job_executions.first.status).to eq :discarded
      expect(job_executions.last.status).to eq :succeeded

      expect(callback_job.job_class).to eq 'TestJob::SuccessCallbackJob'
      expect(callback_job.status).to eq :succeeded
    end
  end

  describe 'adding the currently executing job to a new batch' do
    it 'assigns the currently executing job and child jobs to a new batch' do
      stub_const 'RESULTS', Concurrent::Array.new
      stub_const 'ChildJob', (Class.new(ActiveJob::Base) do
        def perform
        end
      end)

      stub_const 'ParentJob', (Class.new(ActiveJob::Base) do
        include GoodJob::ActiveJobExtensions::Batches

        def perform
          new_batch = GoodJob::Batch.new(on_finish: 'BatchCallbackJob')
          new_batch.add(self)

          # Check that the batch extension accessor and the underlying
          # GoodJob::Job record both reflect the updated batch.
          RESULTS << batch&.id
          RESULTS << GoodJob::CurrentThread.job.batch_id
          RESULTS << GoodJob::CurrentThread.job.batch&.id

          new_batch.add(ChildJob.new)
          new_batch.enqueue
        end
      end)

      parent_active_job = ParentJob.perform_later
      expect(GoodJob::Job.find_by(active_job_id: parent_active_job.job_id).batch_id).to be_nil

      GoodJob.perform_inline

      parent_good_job = GoodJob::Job.find_by(active_job_id: parent_active_job.job_id)
      expect(parent_good_job.batch_id).to be_present
      expect(RESULTS).to eq [parent_good_job.batch_id, parent_good_job.batch_id, parent_good_job.batch_id]

      child_good_job = GoodJob::Job.where(job_class: 'ChildJob').first
      expect(child_good_job.batch_id).to eq parent_good_job.batch_id

      batch = GoodJob::Batch.find(parent_good_job.batch_id)
      expect(batch).to be_finished
      expect(batch.active_jobs.count).to eq 2
      expect(GoodJob::Job.where(job_class: 'BatchCallbackJob').count).to eq 1
    end

    it 'makes the batch accessible via self.batch within perform' do
      stub_const 'ParentJob', (Class.new(ActiveJob::Base) do
        include GoodJob::ActiveJobExtensions::Batches

        def perform
          new_batch = GoodJob::Batch.new(on_finish: 'BatchCallbackJob')
          new_batch.add(self)
          RESULTS << batch&.id
          new_batch.enqueue
        end
      end)

      stub_const 'RESULTS', Concurrent::Array.new
      ParentJob.perform_later
      GoodJob.perform_inline

      parent_good_job = GoodJob::Job.where(job_class: 'ParentJob').first
      expect(RESULTS.first).to eq parent_good_job.batch_id

      batch = GoodJob::Batch.find(parent_good_job.batch_id)
      expect(batch).to be_finished
      expect(GoodJob::Job.where(job_class: 'BatchCallbackJob').count).to eq 1
    end
  end

  describe 'adding to an existing batch' do
    it 'adds jobs to the existing batch' do
      batch = GoodJob::Batch.new(metadata: 'foo')
      batch.enqueue { TestJob.perform_later }

      GoodJob::Batch.find(batch.id).enqueue { TestJob.perform_later }

      batch = GoodJob::Batch.find(batch.id)
      expect(batch.active_jobs.count).to eq 2
    end
  end

  describe 'retrying a discarded batch' do
    it 'retries all discarded jobs in the batch' do
      batch = GoodJob::Batch.enqueue do
        TestJob.perform_later(error: true)
      end

      GoodJob.perform_inline

      batch.reload
      expect(batch).to be_discarded

      expect { batch.retry }.to change { GoodJob::Job.discarded.count }.by(-1)
    end
  end

  describe 'batch deletion' do
    it 'deletes batches only after their callback jobs have completed' do
      batch = GoodJob::Batch.new
      batch.on_finish = "BatchCallbackJob"
      batch.enqueue do
        TestJob.perform_later
      end

      GoodJob.perform_inline

      batch.reload
      expect(batch.jobs_finished_at).to be_present
      expect(batch.finished_at).to be_within(1.second).of(Time.current)
    end
  end

  describe 'callback job that Active Job enqueues after commit while GoodJob expects it not to', skip: !ActiveRecord.respond_to?(:after_all_transactions_commit) do
    before do
      stub_const 'LateCallbackJob', Class.new(ActiveJob::Base) { def perform(*) = nil }
      if Rails.gem_version < Gem::Version.new('8.0.0.alpha')
        # Rails 7.2 lets the queue adapter decide for any value other than :always or :never
        LateCallbackJob.enqueue_after_transaction_commit = false
        allow(GoodJob.configuration).to receive(:enqueue_after_transaction_commit).and_return(true)
      elsif Rails.gem_version >= Gem::Version.new('8.1.0.alpha')
        # Rails 8.1 defers for any truthy value, including :never
        LateCallbackJob.enqueue_after_transaction_commit = :never
      end
    end

    it 'keeps the batch_callback_id on the callback job', skip: !ActiveRecord.respond_to?(:after_all_transactions_commit) || Rails.gem_version.between?(Gem::Version.new('8.0.0.alpha'), Gem::Version.new('8.1.0.alpha')) do
      batch = GoodJob::Batch.new(on_finish: 'LateCallbackJob', callback_queue_name: 'callbacks')
      batch.enqueue { TestJob.perform_later }

      GoodJob.perform_inline('default')

      expect(GoodJob::Job.where(job_class: 'LateCallbackJob').pluck(:batch_callback_id)).to eq [batch.id]
    end
  end

  describe 'Batch.enqueue_all' do
    it 'executes jobs and fires callbacks for all batches' do
      batch_1 = GoodJob::Batch.new(on_finish: "BatchCallbackJob")
      batch_2 = GoodJob::Batch.new(on_finish: "BatchCallbackJob")
      job1a = TestJob.new
      job1b = TestJob.new
      job2a = TestJob.new

      GoodJob::Batch.enqueue_all([
                                   [batch_1, [job1a, job1b]],
                                   [batch_2, [job2a]],
                                 ])

      # Verify correct batch_id assignment before execution
      expect(GoodJob::Job.find_by(active_job_id: job1a.job_id).batch_id).to eq batch_1.id
      expect(GoodJob::Job.find_by(active_job_id: job2a.job_id).batch_id).to eq batch_2.id

      GoodJob.perform_inline

      batch_1.reload
      batch_2.reload
      expect(batch_1).to be_finished
      expect(batch_2).to be_finished
      expect(batch_1.callback_active_jobs.count).to eq 1
      expect(batch_2.callback_active_jobs.count).to eq 1
    end

    it 'handles mixed batches: some with jobs, some empty, callbacks fire for all' do
      batch_with_jobs = GoodJob::Batch.new(on_finish: "BatchCallbackJob")
      batch_empty = GoodJob::Batch.new(on_finish: "BatchCallbackJob")

      GoodJob::Batch.enqueue_all([
                                   [batch_with_jobs, [TestJob.new]],
                                   [batch_empty, []],
                                 ])

      GoodJob.perform_inline

      batch_with_jobs.reload
      batch_empty.reload
      expect(batch_with_jobs.callback_active_jobs.count).to eq 1
      expect(batch_empty.callback_active_jobs.count).to eq 1
    end

    context 'when running inline' do
      let(:adapter) { GoodJob::Adapter.new(execution_mode: :inline) }

      it 'executes jobs inline and callbacks fire' do
        batch = GoodJob::Batch.new(on_finish: "BatchCallbackJob")

        GoodJob::Batch.enqueue_all([[batch, [TestJob.new, TestJob.new]]])

        batch.reload
        expect(batch).to be_finished
        expect(batch.callback_active_jobs.count).to eq 1
      end
    end

    it 'round-trips batch properties through the database' do
      batch = GoodJob::Batch.new(on_finish: "BatchCallbackJob", properties: { user: 'Alice' })
      GoodJob::Batch.enqueue_all([[batch, [TestJob.new]]])

      GoodJob.perform_inline

      reloaded = GoodJob::Batch.find(batch.id)
      expect(reloaded.properties).to eq({ user: 'Alice' })
      expect(reloaded).to be_finished
    end
  end

  describe 'enqueueing concurrency-limited jobs inline' do
    let(:adapter) { GoodJob::Adapter.new(execution_mode: :inline) }

    before do
      allow(GoodJob.deprecator).to receive(:warn)
      stub_const 'JOBS_SEEN', []
      stub_const 'LimitedJob', (Class.new(ActiveJob::Base) do
        include GoodJob::ActiveJobExtensions::Concurrency

        good_job_control_concurrency_with(total_limit: 1, key: -> { arguments.first })

        def perform(_key)
          nil
        end
      end)
      stub_const 'BatchCallbackJob', (Class.new(ActiveJob::Base) do
        def perform(batch, _options)
          JOBS_SEEN << GoodJob::Job.where(batch_id: batch.id).count
        end
      end)
    end

    # Concurrency-limited jobs are enqueued one at a time, and inline each one finishes before the next is enqueued.
    it 'runs callbacks of a re-enqueued batch after all of its jobs are added' do
      batch = GoodJob::Batch.enqueue(on_finish: "BatchCallbackJob") { TestJob.perform_later }
      expect(JOBS_SEEN).to eq [1]

      batch.enqueue([LimitedJob.new('a'), LimitedJob.new('b')])

      expect(JOBS_SEEN).to eq [1, 3]
    end

    it 'runs callbacks of an enqueue_all batch after all of its jobs are added' do
      pending 'enqueue_all marks the batch enqueued before it adds concurrency-limited jobs (#1941)'

      GoodJob::Batch.enqueue_all([[GoodJob::Batch.new(on_finish: "BatchCallbackJob"), [LimitedJob.new('a'), LimitedJob.new('b')]]])

      expect(JOBS_SEEN).to eq [2]
    end

    it 'finishes an enqueue_all batch when concurrency limits reject all of its jobs' do
      pending 'enqueue_all does not check a batch whose jobs were all rejected (#1941)'

      LimitedJob.set(wait: 1.hour).perform_later('a')
      batch = GoodJob::Batch.new(on_finish: "BatchCallbackJob")
      GoodJob::Batch.enqueue_all([[batch, [LimitedJob.new('a')]]])

      expect(JOBS_SEEN).to eq [0]
    end
  end

  describe 'discarding a job from the dashboard' do
    it 'finishes the batch when it was the last unfinished job' do
      batch = GoodJob::Batch.enqueue { TestJob.perform_later }
      GoodJob::Job.find_by(batch_id: batch.id).discard_job("Discarded manually")

      expect(batch.reload).to have_attributes(discarded_at: be_present, finished_at: be_present)
    end

    it 'does not leave the batch succeeded after its other jobs finish' do
      batch = GoodJob::Batch.enqueue do
        TestJob.perform_later
        TestJob.perform_later
      end
      GoodJob::Job.where(batch_id: batch.id).first.discard_job("Discarded manually")
      GoodJob.perform_inline

      expect(batch.reload).to have_attributes(discarded_at: be_present, finished_at: be_present)
    end
  end

  describe 'callbacks when jobs are discarded and retried' do
    let(:callbacks) { { on_discard: "BatchCallbackJob", on_success: "BatchCallbackJob", on_finish: "BatchCallbackJob" } }

    before do
      stub_const 'FAILING', Concurrent::Array.new
      stub_const 'FlakyJob', (Class.new(ActiveJob::Base) do
        discard_on StandardError

        def perform(name)
          raise "Discard me" if FAILING.include?(name)
        end
      end)
    end

    def callback_events(batch)
      GoodJob::Job.where(batch_callback_id: batch.id).map { |job| job.active_job.arguments.last[:event] }
    end

    def job_named(name)
      GoodJob::Job.where(job_class: 'FlakyJob').find { |job| job.active_job.arguments == [name] }
    end

    def new_callback_events(batch)
      previous_ids = GoodJob::Job.where(batch_callback_id: batch.id).ids
      yield
      GoodJob.perform_inline
      GoodJob::Job.where(batch_callback_id: batch.id).where.not(id: previous_ids).map { |job| job.active_job.arguments.last[:event] }
    end

    GoodJob::Configuration::LOCK_STRATEGIES.each do |lock_strategy|
      context "with the #{lock_strategy} lock strategy" do
        before { allow(GoodJob.configuration).to receive(:lock_strategy).and_return(lock_strategy) }

        it 'runs on_success only once every discarded job was retried and succeeded' do
          FAILING.push('a', 'b')
          batch = GoodJob::Batch.new
          expect(new_callback_events(batch) { batch.enqueue([FlakyJob.new('a'), FlakyJob.new('b')], **callbacks) }).to contain_exactly(:discard, :finish)

          FAILING.clear
          expect(new_callback_events(batch) { job_named('a').retry_job }).to eq [:finish]
          expect(batch.reload).to be_discarded

          expect(new_callback_events(batch) { job_named('b').retry_job }).to contain_exactly(:success, :finish)
          expect(batch.reload).to be_succeeded
        end

        it 'finishes the batch when its last unfinished job is discarded' do
          batch = GoodJob::Batch.enqueue(**callbacks) { FlakyJob.perform_later('a') }

          expect(new_callback_events(batch) { job_named('a').discard_job("Discarded manually") }).to contain_exactly(:discard, :finish)
          expect(batch.reload).to have_attributes(discarded_at: be_present, finished_at: be_present)
        end

        it 'runs each callback once when a running continuation is force discarded' do
          skip "ActiveJob::Continuable is not available in this Rails version" unless defined?(ActiveJob::Continuable)

          stub_const 'STARTED', Concurrent::Event.new
          stub_const 'DISCARDED', Concurrent::Event.new
          stub_const 'RESULTS', Concurrent::Array.new
          stub_const 'ContinuableJob', (Class.new(ActiveJob::Base) do
            include ActiveJob::Continuable

            self.resume_options = { wait: 0 }

            def perform
              step :process do |step|
                STARTED.set
                DISCARDED.wait(10)
                step.checkpoint!
                RESULTS << :completed
              end
            end
          end)
          batch = GoodJob::Batch.enqueue(**callbacks) { ContinuableJob.perform_later }

          performing = rails_promise { GoodJob::Job.perform_with_lock(lock_id: SecureRandom.uuid, lock_strategy: lock_strategy) }
          expect(STARTED.wait(10)).to be true
          GoodJob::Job.find_by!(batch_id: batch.id).force_discard_job("Discarded manually")
          expect(callback_events(batch)).to contain_exactly(:discard, :finish)
          DISCARDED.set
          performing.value!
          GoodJob.perform_inline

          expect(RESULTS).to be_empty
          expect(callback_events(batch)).to contain_exactly(:discard, :finish)
          expect(batch.reload).to have_attributes(discarded_at: be_present, finished_at: be_present)
        ensure
          DISCARDED.set if defined?(DISCARDED)
          performing&.wait(10)
        end
      end
    end

    describe 'when another job finishes between a job being saved as discarded and its batch check' do
      before do
        stub_const 'UnhandledJob', Class.new(ActiveJob::Base) { def perform = raise("Unhandled") }
        stub_const 'RetryStoppedJob', (Class.new(ActiveJob::Base) do
          retry_on StandardError, attempts: 1
          def perform = raise("Retry stopped")
        end)
        stub_const 'InterruptedJob', (Class.new(ActiveJob::Base) do
          include GoodJob::ActiveJobExtensions::InterruptErrors

          def perform = nil
        end)
        FAILING << 'bad'
      end

      # Job#perform saves the job. Its batch check only runs with the perform_unlocked callbacks.
      def finish_other_job_before_batch_check(discarded_job)
        batch = GoodJob::Batch.enqueue([discarded_job, FlakyJob.new('good')], **callbacks)
        record = GoodJob::Job.find(discarded_job.job_id)
        record.update!(performed_at: 1.minute.ago) if discarded_job.is_a?(InterruptedJob)
        record.perform(lock_id: SecureRandom.uuid)
        GoodJob::Job.find(job_named('good').id).tap { |job| job.perform(lock_id: SecureRandom.uuid) }.run_callbacks(:perform_unlocked)
        events_before = callback_events(batch)
        record.run_callbacks(:perform_unlocked)
        [batch, events_before]
      end

      {
        'discard_on' => -> { FlakyJob.new('bad') },
        'an unhandled error' => -> { UnhandledJob.new },
        'retry_on with no attempts left' => -> { RetryStoppedJob.new },
        'an interrupt' => -> { InterruptedJob.new },
      }.each do |description, build_job|
        it "does not run on_success after #{description}" do
          batch, events_before = finish_other_job_before_batch_check(build_job.call)

          expect(events_before).to eq [:finish]
          expect(callback_events(batch)).to contain_exactly(:finish, :discard)
          expect(batch.reload).to be_discarded
        end

        it "does not run on_success after #{description} when jobs are not preserved" do
          allow(GoodJob).to receive(:preserve_job_records).and_return(false)
          batch, events_before = finish_other_job_before_batch_check(build_job.call)

          expect(events_before).to eq [:finish]
          expect(callback_events(batch)).to contain_exactly(:finish, :discard)
          expect(batch.reload).to be_discarded
        end
      end
    end

    it 'saves a discarded job only once it holds the lock on its batch' do
      FAILING << 'a'
      batch = GoodJob::Batch.enqueue([FlakyJob.new('a')], **callbacks)
      job = job_named('a')
      performing = nil

      GoodJob::BatchRecord.transaction do
        batch._record.with_advisory_lock(function: "pg_advisory_xact_lock") do
          performing = rails_promise { GoodJob::Job.perform_with_lock(lock_id: SecureRandom.uuid) }
          wait_until { expect(PgLock.current_database.advisory_lock.where(granted: false).count).to eq 1 }
          expect(job.reload.finished_at).to be_nil
        end
      end
      performing.value!

      expect(job.reload).to be_discarded
      expect(callback_events(batch)).to contain_exactly(:discard, :finish)
    ensure
      performing&.wait(10)
    end

    it 'runs on_discard once when a discarded job is retried before its batch check' do
      FAILING << 'a'
      batch = GoodJob::Batch.enqueue([FlakyJob.new('a')], **callbacks)
      stale_job = job_named('a')
      stale_job.perform(lock_id: SecureRandom.uuid)
      FAILING.clear
      job_named('a').retry_job
      stale_job.run_callbacks(:perform_unlocked)
      expect(callback_events(batch)).to eq [:discard]
      GoodJob.perform_inline

      expect(callback_events(batch)).to contain_exactly(:discard, :success, :finish)
      expect(batch.reload).to be_succeeded
    end

    it 'runs on_discard again only after no job was discarded' do
      FAILING.push('a', 'b')
      batch = GoodJob::Batch.enqueue([FlakyJob.new('a'), FlakyJob.new('b')], **callbacks)
      GoodJob.perform_inline

      expect(new_callback_events(batch) { job_named('a').retry_job }).to eq [:finish]
      expect(new_callback_events(batch) { batch.retry }).to contain_exactly(:discard, :finish)
    end

    it 'clears the discard when the last discarded job is retried while another retried job is unfinished' do
      FAILING.push('a', 'b')
      batch = GoodJob::Batch.enqueue([FlakyJob.new('a'), FlakyJob.new('b')], **callbacks)
      GoodJob.perform_inline
      FAILING.clear

      job_named('a').retry_job
      expect(batch.reload).to have_attributes(discarded_at: be_present, jobs_finished_at: nil, finished_at: nil)
      job_named('b').retry_job
      expect(batch.reload).to have_attributes(discarded_at: nil, jobs_finished_at: nil, finished_at: nil)
      expect(new_callback_events(batch) { nil }).to contain_exactly(:success, :finish)
    end

    it 'keeps the batch discarded when a retry is aborted by an enqueue callback' do
      FAILING << 'a'
      batch = GoodJob::Batch.enqueue([FlakyJob.new('a')], **callbacks)
      GoodJob.perform_inline
      FlakyJob.before_enqueue { throw :abort }

      expect(new_callback_events(batch) { job_named('a').retry_job }).to be_empty
      expect(new_callback_events(batch) { batch.retry }).to eq [:finish]
      expect(batch.reload).to be_discarded
    end

    context 'when the batch has never been enqueued' do
      it 'runs no callbacks until the batch is enqueued' do
        FAILING.push('a', 'b')
        batch = GoodJob::Batch.new(**callbacks)
        batch.add([FlakyJob.new('a'), FlakyJob.new('good')])
        batch.add([FlakyJob.set(wait: 1.hour).perform_later('b'), FlakyJob.set(wait: 1.hour).perform_later('c')])

        events = new_callback_events(batch) do
          GoodJob.perform_inline
          job_named('b').discard_job("Discarded manually")
          job_named('c').force_discard_job("Discarded manually")
          job_named('a').retry_job
          GoodJob.perform_inline
          batch.retry
        end
        expect(events).to be_empty
        expect(batch.reload).to have_attributes(discarded_at: be_present, finished_at: nil)

        expect(new_callback_events(batch) { batch.enqueue }).to contain_exactly(:discard, :finish)
      end

      it 'runs on_discard at enqueue while other jobs are unfinished' do
        FAILING.push('a', 'b')
        batch = GoodJob::Batch.new(**callbacks)
        new_callback_events(batch) { batch.add([FlakyJob.new('a')]) }

        batch.enqueue([FlakyJob.new('b')])
        expect(callback_events(batch)).to eq [:discard]
        expect(new_callback_events(batch) { nil }).to eq [:finish]
      end

      it 'runs on_discard once when the batch is enqueued between a job being saved as discarded and its batch check' do
        FAILING << 'a'
        batch = GoodJob::Batch.new(**callbacks)
        batch.add([FlakyJob.new('a')])
        job = job_named('a')
        job.perform(lock_id: SecureRandom.uuid)

        batch.enqueue
        job.run_callbacks(:perform_unlocked)
        expect(callback_events(batch)).to contain_exactly(:discard, :finish)
      end

      it 'runs on_discard once when a job is discarded while enqueue adds jobs' do
        FAILING << 'a'
        batch = GoodJob::Batch.new(**callbacks)
        allow(batch).to receive(:add).and_wrap_original do |original, *args|
          original.call(*args).tap do
            GoodJob.perform_inline
            expect(callback_events(batch)).to be_empty
          end
        end

        expect(new_callback_events(batch) { batch.enqueue([FlakyJob.new('a')]) }).to contain_exactly(:discard, :finish)
      end

      it 'runs on_success when an already discarded job is retried before the batch is enqueued' do
        FAILING << 'a'
        batch = GoodJob::Batch.new(**callbacks)
        expect(new_callback_events(batch) { batch.add { FlakyJob.perform_later('a') } }).to be_empty

        FAILING.clear
        expect(new_callback_events(batch) { job_named('a').retry_job }).to be_empty
        expect(new_callback_events(batch) { batch.enqueue }).to contain_exactly(:success, :finish)
      end

      it 'counts an already discarded job in the first round' do
        FAILING.push('a', 'b')
        batch = GoodJob::Batch.new(**callbacks)
        new_callback_events(batch) { batch.add([FlakyJob.new('a')]) }
        new_callback_events(batch) { batch.enqueue([FlakyJob.new('b')]) }
        FAILING.clear

        expect(new_callback_events(batch) { job_named('b').retry_job }).to eq [:finish]
        expect(new_callback_events(batch) { job_named('a').retry_job }).to contain_exactly(:success, :finish)
      end
    end

    it 'does not run on_discard again when enqueued from an instance loaded before the first enqueue' do
      FAILING << 'a'
      stale_batch = GoodJob::Batch.new(**callbacks)
      stale_batch.save
      new_callback_events(stale_batch) { GoodJob::Batch.find(stale_batch.id).enqueue([FlakyJob.new('a')]) }

      expect(new_callback_events(stale_batch) { stale_batch.enqueue([FlakyJob.new('good')]) }).to contain_exactly(:success, :finish)
    end

    it 'runs on_discard once for each batch from enqueue_all' do
      FAILING.push('a', 'b')
      batches = %w[a b].map { |name| [GoodJob::Batch.new(**callbacks), [FlakyJob.new(name)]] }
      GoodJob::Batch.enqueue_all(batches)
      GoodJob.perform_inline

      expect(batches.map { |batch, _jobs| callback_events(batch) }).to all contain_exactly(:discard, :finish)
    end

    context 'when the batch has been enqueued at least once and an earlier job is discarded' do
      let(:batch) { GoodJob::Batch.new(**callbacks) }

      before do
        FAILING.push('a', 'b', 'c')
        new_callback_events(batch) { batch.enqueue([FlakyJob.new('a')]) }
      end

      it 'runs on_success once every job discarded in this round was retried' do
        expect(new_callback_events(batch) { batch.enqueue([FlakyJob.new('b'), FlakyJob.new('c')]) }).to contain_exactly(:discard, :finish)
        FAILING.clear

        expect(new_callback_events(batch) { job_named('b').retry_job }).to eq [:finish]
        expect(new_callback_events(batch) { job_named('c').retry_job }).to contain_exactly(:success, :finish)
        expect(job_named('a')).to be_discarded
        expect(batch.reload).to be_succeeded
      end

      it 'counts jobs that are discarded before enqueue returns or added afterwards' do
        allow(batch).to receive(:add).and_wrap_original do |original, *args|
          original.call(*args).tap { GoodJob.perform_inline }
        end
        events = new_callback_events(batch) do
          batch.enqueue([FlakyJob.new('b')])
          batch.add([FlakyJob.new('c')])
        end
        expect(events).to contain_exactly(:discard, :finish)
        expect(batch.reload.discarded_at).to be < batch.enqueued_at
        FAILING.clear

        expect(new_callback_events(batch) { job_named('c').retry_job }).to eq [:finish]
        expect(new_callback_events(batch) { job_named('b').retry_job }).to contain_exactly(:success, :finish)
      end

      it 'counts the earlier job in this round when it is retried during the round' do
        batch.enqueue([FlakyJob.new('good')])
        job_named('a').retry_job
        expect(new_callback_events(batch) { nil }).to contain_exactly(:discard, :finish)
        FAILING.clear

        expect(new_callback_events(batch) { job_named('a').retry_job }).to contain_exactly(:success, :finish)
      end

      it 'runs the callbacks again when the earlier job is retried after the round finished' do
        expect(new_callback_events(batch) { batch.enqueue([FlakyJob.new('good')]) }).to contain_exactly(:success, :finish)
        expect(new_callback_events(batch) { job_named('a').retry_job }).to contain_exactly(:discard, :finish)
      end

      it 'keeps the batch discarded when the earlier job is retried while a job of this round is discarded' do
        new_callback_events(batch) { batch.enqueue([FlakyJob.new('b')]) }
        FAILING.clear

        expect(new_callback_events(batch) { job_named('a').retry_job }).to eq [:finish]
        expect(batch.reload).to be_discarded
      end

      it 'retries jobs from every round with Batch#retry' do
        new_callback_events(batch) { batch.enqueue([FlakyJob.new('b')]) }
        FAILING.clear

        expect(new_callback_events(batch) { batch.retry }).to contain_exactly(:success, :finish)
        expect(job_named('a')).to be_succeeded
      end

      it 'runs on_success when no jobs are added' do
        expect(new_callback_events(batch) { batch.enqueue }).to contain_exactly(:success, :finish)
      end
    end

    it 'counts a discarded job that finished first but was saved last' do
      FAILING.push('a', 'b')
      batch = GoodJob::Batch.enqueue([FlakyJob.new('a'), FlakyJob.new('b')], **callbacks)
      extend ActiveSupport::Testing::TimeHelpers

      travel_to(1.minute.from_now) { job_named('b').perform(lock_id: SecureRandom.uuid) }
      job_named('a').perform(lock_id: SecureRandom.uuid)
      expect(batch.reload.discarded_at).to eq job_named('a').finished_at
      FAILING.clear

      expect(new_callback_events(batch) { job_named('b').retry_job }).to eq [:finish]
      expect(batch.reload).to be_discarded
    end

    it 'retries jobs in the same transaction when their class enqueues after commit', skip: !ActiveRecord.respond_to?(:after_all_transactions_commit) do
      FlakyJob.enqueue_after_transaction_commit = Rails.gem_version < Gem::Version.new('8.0.0.alpha') ? :always : true
      FAILING << 'a'
      batch = GoodJob::Batch.enqueue([FlakyJob.new('a')], **callbacks)
      GoodJob.perform_inline

      [-> { batch.retry }, -> { job_named('a').retry_job }].each do |retry_it|
        retries = []
        ActiveSupport::Notifications.subscribed(->(event) { retries << event.payload[:job].job_id }, 'enqueue_retry.active_job') do
          GoodJob::Job.transaction do
            retry_it.call
            expect(job_named('a')).to have_attributes(finished_at: nil, batch_id: batch.id)
          end
        end
        expect(retries).to eq [job_named('a').id]
        GoodJob.perform_inline
        expect(batch.reload).to be_discarded
      end
    end

    it 'does not discard a job that finished while the discard waited for the batch' do
      batch = GoodJob::Batch.enqueue([FlakyJob.new('a')], **callbacks)
      stale_jobs = Array.new(2) { job_named('a') }
      GoodJob.perform_inline

      expect { stale_jobs[0].discard_job("Discarded manually") }.to raise_error(GoodJob::Job::ActionForStateMismatchError)
      expect { stale_jobs[1].force_discard_job("Discarded manually") }.to raise_error(GoodJob::Job::ActionForStateMismatchError)
      expect(callback_events(batch)).to contain_exactly(:success, :finish)
      expect(batch.reload).to be_succeeded
    end

    it 'finishes the batch when its last unfinished callback job is discarded' do
      batch = GoodJob::Batch.enqueue([FlakyJob.new('a')], on_finish: "BatchCallbackJob")
      GoodJob.perform_inline(limit: 1)
      GoodJob::Job.find_by!(batch_callback_id: batch.id).discard_job("Discarded manually")

      expect(batch.reload).to be_finished
    end

    context 'when running inline' do
      let(:adapter) { GoodJob::Adapter.new(execution_mode: :inline) }

      it 'runs callbacks after the discard commits' do
        stub_const 'OPEN_TRANSACTIONS', []
        BatchCallbackJob.before_perform { OPEN_TRANSACTIONS << GoodJob::Job.connection.transaction_open? }
        batch = GoodJob::Batch.enqueue(**callbacks) { FlakyJob.set(wait: 1.hour).perform_later('a') }

        job_named('a').discard_job("Discarded manually")

        expect(OPEN_TRANSACTIONS).to eq [false, false]
        expect(batch.reload).to be_finished
      end

      it 'runs on_discard once after enqueue with a block' do
        FAILING << 'a'
        batch = GoodJob::Batch.enqueue(**callbacks) do
          FlakyJob.perform_later('a')
          FlakyJob.perform_later('good')
        end

        expect(callback_events(batch)).to contain_exactly(:discard, :finish)
        expect(batch.reload).to be_finished
      end
    end
  end

  it 'finishes a batch that a running job was moved into from another thread' do
    pending 'known limitation: the worker checks the batch the job was in when it started (#1941)'

    stub_const 'MOVE_JOB', []
    stub_const 'MovingJob', (Class.new(ActiveJob::Base) do
      def perform
        Thread.new { Rails.application.executor.wrap { MOVE_JOB.first.call } }.join
      end
    end)
    job = MovingJob.perform_later
    batch = GoodJob::Batch.new
    MOVE_JOB << -> { batch.enqueue([job]) }

    GoodJob.perform_inline

    expect(batch.reload).to be_finished
  end

  describe 'callback job class that enqueues after transaction commit', skip: !ActiveRecord.respond_to?(:after_all_transactions_commit) do
    before do
      stub_const 'ENQUEUE_CALLBACKS', []
      stub_const 'AfterCommitCallbackJob', (Class.new(ActiveJob::Base) do
        self.enqueue_after_transaction_commit = Rails.gem_version < Gem::Version.new('8.0.0.alpha') ? :always : true

        before_enqueue { |job| ENQUEUE_CALLBACKS << [:before, job.arguments.last[:event], GoodJob::Batch.current_batch_callback_id] }
        around_enqueue do |job, block|
          ENQUEUE_CALLBACKS << [:around, job.arguments.last[:event]]
          block.call
        end
        after_enqueue { |job| ENQUEUE_CALLBACKS << [:after, job.arguments.last[:event], job.provider_job_id.present?] }

        def perform(_batch, _options)
          nil
        end
      end)
    end

    it 'inserts the callback jobs before the batch can be marked finished' do
      batch = GoodJob::Batch.new(on_finish: "AfterCommitCallbackJob", on_success: "AfterCommitCallbackJob", callback_queue_name: "callbacks", callback_priority: 10)
      batch.enqueue { TestJob.perform_later }

      GoodJob.perform_inline("default")

      callback_jobs = GoodJob::Job.where(batch_callback_id: batch.id)
      expect(callback_jobs.map(&:queue_name)).to eq %w[callbacks callbacks]
      expect(callback_jobs.map(&:priority)).to eq [10, 10]
      expect(callback_jobs.map(&:batch_id)).to eq [nil, nil]
      expect(batch.reload).to have_attributes(jobs_finished_at: be_present, finished_at: nil)
      expect(ENQUEUE_CALLBACKS).to eq [
        [:before, :success, batch.id], [:around, :success], [:after, :success, true],
        [:before, :finish, batch.id], [:around, :finish], [:after, :finish, true]
      ]

      GoodJob.perform_inline("callbacks")

      expect(callback_jobs.reload.map(&:finished_at)).to all(be_present)
      expect(batch.reload).to be_finished
    end

    it 'inserts the discard callback job before the batch can be marked finished' do
      batch = GoodJob::Batch.new(on_discard: "AfterCommitCallbackJob", callback_queue_name: "callbacks")
      batch.enqueue { TestJob.perform_later(error: true) }

      GoodJob.perform_inline("default")

      expect(GoodJob::Job.where(batch_callback_id: batch.id, finished_at: nil).count).to eq 1
      expect(batch.reload).to have_attributes(discarded_at: be_present, finished_at: nil)

      GoodJob.perform_inline("callbacks")

      expect(batch.reload).to be_finished
    end

    context 'when running inline' do
      let(:adapter) { GoodJob::Adapter.new(execution_mode: :inline) }

      it 'runs the callback job after the batch transaction commits' do
        batch = GoodJob::Batch.new(on_finish: "AfterCommitCallbackJob")
        batch.enqueue { TestJob.perform_later }

        expect(GoodJob::Job.where(batch_callback_id: batch.id).map(&:finished_at)).to contain_exactly(be_present)
        expect(batch.reload).to be_finished
      end
    end
  end
end
