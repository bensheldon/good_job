# frozen_string_literal: true

require 'rails_helper'

RSpec.describe GoodJob::ActiveJobExtensions::InterruptErrors do
  before do
    ActiveJob::Base.queue_adapter = GoodJob::Adapter.new(execution_mode: :external)

    stub_const 'TestJob', (Class.new(ActiveJob::Base) do
      include GoodJob::ActiveJobExtensions::InterruptErrors

      def perform
      end
    end)
  end

  context 'when a dequeued job has a performed_at but no finished_at' do
    before do
      active_job = TestJob.perform_later
      good_job = GoodJob::Job.find_by(active_job_id: active_job.job_id)
      good_job.update!(performed_at: Time.current, finished_at: nil)
      good_job.executions.create!(performed_at: Time.current, finished_at: nil)
    end

    it 'raises a GoodJob::InterruptError' do
      expect { GoodJob.perform_inline }.to raise_error(GoodJob::InterruptError)
      expect(GoodJob::Job.last).to have_attributes(
        error: start_with('GoodJob::InterruptError: Interrupted after starting perform at'),
        error_event: "interrupted"
      )
    end

    it 'does not create a new execution' do
      TestJob.retry_on GoodJob::InterruptError

      expect { GoodJob.perform_inline }.not_to raise_error
      expect(GoodJob::Job.count).to eq(1)
      expect(GoodJob::Execution.count).to eq(2)

      job = GoodJob::Job.first
      expect(job.executions.count).to eq(2)
      expect(job).to have_attributes(
        performed_at: be_blank,
        finished_at: be_blank,
        error: start_with('GoodJob::InterruptError: Interrupted after starting perform at'),
        error_event: "retried"
      )

      # JRuby's monotonic clock has lower resolution; a near-zero duration (computed as the
      # time between perform start and interruption detection) may be stored/returned as nil via AR-JDBC.
      duration_matcher = Concurrent.on_jruby? ? anything : be_present

      initial_execution = job.executions.first
      expect(initial_execution).to have_attributes(
        performed_at: be_present,
        finished_at: be_present,
        duration: duration_matcher,
        error: start_with('GoodJob::InterruptedError: Interrupted after starting perform at'),
        error_event: "interrupted"
      )

      retried_execution = job.executions.last
      expect(retried_execution).to have_attributes(
        performed_at: be_present,
        finished_at: be_present,
        duration: duration_matcher,
        error: start_with('GoodJob::InterruptError: Interrupted after starting perform at'),
        error_event: "retried"
      )
    end
  end

  context 'when an interrupted job without the extension performs another job that has it' do
    before do
      stub_const 'AnotherTestJob', (Class.new(ActiveJob::Base) do
        def perform
          TestJob.perform_now
        end
      end)

      active_job = AnotherTestJob.perform_later
      good_job = GoodJob::Job.find_by(active_job_id: active_job.job_id)
      good_job.update!(performed_at: Time.current, finished_at: nil)
    end

    it 'does not raise, because the other job was not interrupted' do
      expect { GoodJob.perform_inline }.not_to raise_error
      expect(GoodJob::Job.last).to have_attributes(error: nil, finished_at: be_present)
    end
  end

  context 'when dequeued job does not have performed at' do
    before do
      TestJob.perform_later
    end

    it 'does not raise' do
      expect { GoodJob.perform_inline }.not_to raise_error
    end
  end
end
