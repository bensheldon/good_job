# frozen_string_literal: true

require 'rails_helper'

describe GoodJob::Capsule do
  describe '#initialize' do
    it 'does not start' do
      capsule = described_class.new
      expect(capsule).not_to be_running
    end
  end

  describe '#start' do
    it 'creates execution objects' do
      capsule = described_class.new
      expect { capsule.start }
        .to change(GoodJob::Notifier.instances, :size).by(1)
        .and change(GoodJob::Scheduler.instances, :size).by(1)
        .and change(GoodJob::Poller.instances, :size).by(1)
        .and change(GoodJob::Poller.instances, :size).by(1)
      capsule.shutdown
    end

    it 'enqueues cron jobs' do
      stub_const 'TestJob', (Class.new(ActiveJob::Base) do
        def perform
        end
      end)
      ActiveJob::Base.queue_adapter = GoodJob::Adapter.new(execution_mode: :external)
      options = { enable_cron: true, cron: { example: { cron: '* * * * * *', class: 'TestJob' } } }
      capsule = described_class.new(configuration: GoodJob::Configuration.new(options))
      capsule.start

      wait_until(max: 5) do
        expect(GoodJob::Job.where(cron_key: 'example').count).to be > 0
      end
      capsule.shutdown
    end

    it 'enqueues cron jobs from the graceful restart period' do
      stub_const 'TestJob', (Class.new(ActiveJob::Base) do
        def perform
        end
      end)
      ActiveJob::Base.queue_adapter = GoodJob::Adapter.new(execution_mode: :external)
      options = {
        enable_cron: true,
        cron: { example: { cron: '0 * * * * *', class: 'TestJob' } },
        cron_graceful_restart_period: 5.minutes,
      }
      capsule = described_class.new(configuration: GoodJob::Configuration.new(options))
      # Start in the middle of a minute so the restart period covers the same 5 times that the spec counts
      Timecop.travel(Time.current.at_beginning_of_minute + 30.seconds) do
        started_at = Time.current
        capsule.start

        wait_until(max: 5) do
          expect(GoodJob::Job.where(cron_key: 'example', cron_at: ...started_at).count).to eq 5
        end
        capsule.shutdown
      end
    end

    it 'is safe to call from multiple threads' do
      capsule = described_class.new
      Array.new(100) { Thread.new { capsule.start } }.each(&:join)
      capsule.shutdown
      expect(GoodJob::Scheduler.instances.size).to eq 1
    end

    it 'does not start if previously shutdown' do
      capsule = described_class.new
      capsule.shutdown

      expect { capsule.start }.not_to change(capsule, :running?).from(false)
    end
  end

  describe '#restart' do
    it 'can start a previously shutdown capsule' do
      capsule = described_class.new
      capsule.shutdown

      expect { capsule.restart }.to change(capsule, :running?).from(false).to(true)
      expect { capsule.restart }.not_to change(capsule, :running?).from(true)
      expect { capsule.shutdown }.to change(capsule, :running?).from(true).to(false)
    end

    it 'unregisters the components it replaces' do
      capsule = described_class.new
      capsule.start
      replaced_schedulers = GoodJob::Scheduler.instances.dup
      replaced_notifiers = GoodJob::Notifier.instances.dup
      replaced_pollers = GoodJob::Poller.instances.dup

      capsule.restart

      expect(GoodJob::Scheduler.instances).not_to include(*replaced_schedulers)
      expect(GoodJob::Notifier.instances).not_to include(*replaced_notifiers)
      expect(GoodJob::Poller.instances).not_to include(*replaced_pollers)
      expect(GoodJob::Scheduler.instances.size).to eq replaced_schedulers.size
    end
  end

  describe '#shutdown' do
    it 'shuts down the capsule' do
      capsule = described_class.new
      capsule.start

      expect { capsule.shutdown }.to change(capsule, :running?).from(true).to(false)
      expect(GoodJob::Notifier.instances).to all be_shutdown
    end

    it 'operates if the capsule has not been started' do
      capsule = described_class.new
      expect { capsule.shutdown }.not_to raise_error
    end
  end

  describe 'idle?' do
    before do
      stub_const "ACTIVE_EVENT", Concurrent::Event.new
      stub_const "WAIT_EVENT", Concurrent::Event.new

      stub_const("TestJob", Class.new(ActiveJob::Base) do
        self.queue_adapter = GoodJob::Adapter.new(execution_mode: :external)
        def perform
          ACTIVE_EVENT.set
          WAIT_EVENT.wait(10)
        end
      end)
    end

    it 'returns true if no threads are active' do
      capsule = described_class.new
      expect(capsule).to be_idle
    end

    it 'returns false if started in last N seconds' do
      capsule = described_class.new
      capsule.start
      expect(capsule).not_to be_idle(10.seconds)
      capsule.shutdown
    end

    it 'returns false if there is an active thread' do
      capsule = described_class.new
      capsule.start

      TestJob.perform_later
      capsule.create_thread

      ACTIVE_EVENT.wait(5)

      expect(capsule).not_to be_idle

      WAIT_EVENT.set
      capsule.shutdown
    end

    it 'can look for activity in the last N seconds' do
      capsule = described_class.new
      capsule.start

      TestJob.perform_later
      capsule.create_thread

      ACTIVE_EVENT.wait(5)
      WAIT_EVENT.set

      wait_until { expect(capsule.idle?(1.second)).to be true }
    end
  end

  describe '#create_thread' do
    it 'passes the job state to the scheduler' do
      scheduler = instance_double(GoodJob::Scheduler, create_thread: nil, shutdown?: true, shutdown: nil)
      allow(GoodJob::Scheduler).to receive(:new).and_return(scheduler)
      job_state = { animal: "cat" }

      capsule = described_class.new
      capsule.start
      capsule.create_thread(job_state)

      expect(scheduler).to have_received(:create_thread).with(job_state)
    end

    it 'starts the capsule if it is not running' do
      capsule = described_class.new
      expect { capsule.create_thread }.to change(capsule, :running?).from(false).to(true)
    end

    it 'does not start the capsule if it has been shutdown' do
      capsule = described_class.new
      capsule.start
      capsule.shutdown
      expect { capsule.create_thread }.not_to change(capsule, :running?).from(false)
    end

    it 'returns nil if the capsule is not running' do
      capsule = described_class.new
      capsule.shutdown
      expect(capsule.create_thread).to be_nil
    end
  end

  describe 'advisory_lock_heartbeat' do
    it "uses the capsule's configuration rather than the global one" do
      allow(GoodJob.configuration).to receive(:advisory_lock_heartbeat).and_return(false)
      configuration = GoodJob::Configuration.new({ advisory_lock_heartbeat: true })
      capsule = described_class.new(configuration: configuration)
      capsule.start

      dedicated_connection = capsule.instance_variable_get(:@dedicated_connection)
      expect(dedicated_connection.instance_variable_get(:@connection_resource).retirement_age).to be_nil
      expect(capsule.instance_variable_get(:@process_heartbeat).instance_variable_get(:@advisory_lock_heartbeat)).to be true
      capsule.shutdown
    end
  end
end
