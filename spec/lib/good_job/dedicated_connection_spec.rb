# frozen_string_literal: true

require 'rails_helper'

RSpec.describe GoodJob::DedicatedConnection do
  let(:dedicated_connection) { described_class.new }

  after do
    dedicated_connection.shutdown
  end

  describe '#connected?' do
    it 'becomes true when connected and false when shut down' do
      dedicated_connection.start
      expect(dedicated_connection.connected?(timeout: 5)).to be true

      expect { dedicated_connection.shutdown }.to change(dedicated_connection, :connected?).from(true).to(false)
    end

    it 'remains true through multiple connection errors until CONNECTION_ERRORS_REPORTING_THRESHOLD is reached' do
      error_event = Concurrent::Event.new
      allow(GoodJob).to receive(:_on_thread_error) { error_event.set }
      stub_const('GoodJob::DedicatedConnection::RECONNECT_INTERVAL', 0.1)
      stub_const('GoodJob::DedicatedConnection::CONNECTION_ERRORS_REPORTING_THRESHOLD', 3)

      faults = Concurrent::AtomicFixnum.new(0)
      dedicated_connection.every(0.05) do
        faults.increment
        raise ActiveRecord::ConnectionNotEstablished
      end
      dedicated_connection.start
      expect(dedicated_connection.connected?(timeout: 5)).to be true

      expect(error_event.wait(5)).to be true
      expect(faults.value).to be >= 3
      expect(dedicated_connection).not_to be_connected
    end
  end

  it 'executes a noop SQL query every KEEPALIVE_INTERVAL to keep the connection alive' do
    stub_const('GoodJob::DedicatedConnection::KEEPALIVE_INTERVAL', 0.1)
    dedicated_connection.start
    original_keepalive = dedicated_connection.instance_variable_get(:@last_keepalive_time)

    wait_until { expect(dedicated_connection.instance_variable_get(:@last_keepalive_time)).to be > original_keepalive }
  end

  it 'runs hooks in the order they were attached, and disconnects after them' do
    events = Concurrent::Array.new
    dedicated_connection.on_connect { events << :connect_first }
    dedicated_connection.on_connect { events << :connect_second }
    dedicated_connection.on_disconnect { |generation, replaced| events << [:disconnect, generation.value.active?, replaced] }
    dedicated_connection.start
    wait_until { expect(events).to eq [:connect_first, :connect_second] }

    dedicated_connection.shutdown
    expect(events.last).to eq [:disconnect, true, false]
  end

  describe '#shutdown' do
    it 'does not wait for blocked disconnect hooks beyond its timeout and FORCED_FINISH_TIMEOUT' do
      stub_const('GoodJob::DedicatedConnection::FORCED_FINISH_TIMEOUT', 0.3)
      release = Concurrent::Event.new
      dedicated_connection.on_disconnect { release.wait(5) }
      dedicated_connection.start
      expect(dedicated_connection.connected?(timeout: 5)).to be true

      started_at = Time.current
      expect(dedicated_connection.shutdown(timeout: nil)).to be false
      expect(dedicated_connection.shutdown(timeout: 0.2)).to be false
      expect(Time.current - started_at).to be < 1

      # Waiting again waits for the blocked hook to finish
      expect(dedicated_connection).not_to be_shutdown
      Thread.new do
        sleep 0.3
        release.set
      end
      expect(dedicated_connection.shutdown(timeout: -1)).to be true
      expect(dedicated_connection).to be_shutdown
    ensure
      release.set
      wait_until { expect(dedicated_connection).to be_shutdown }
    end
  end

  it 'stops the reactor when its Resource fails, and starts again' do
    allow(GoodJob).to receive(:_on_thread_error)
    dedicated_connection.start
    expect(dedicated_connection.connected?(timeout: 5)).to be true
    dedicated_connection.reactor.resources.first.fail!(RuntimeError.new("fail"))
    wait_until { expect(dedicated_connection).to be_shutdown }

    dedicated_connection.start
    wait_until { expect(dedicated_connection).to be_running }
    expect(dedicated_connection.post { |conn| conn.select_value("SELECT 1") }.value!).to eq 1
  end

  it 'stops the reactor when reporting a fault raises, and starts again' do
    reported = Concurrent::Array.new
    allow(GoodJob).to receive(:_on_thread_error) do |error|
      reported << error.message
      raise "reporting failed" if error.message == "hook failed"
    end
    attempts = Concurrent::AtomicFixnum.new(0)
    dedicated_connection.on_connect { raise "hook failed" if attempts.increment == 1 }
    dedicated_connection.start
    wait_until { expect(dedicated_connection).to be_shutdown }
    expect(dedicated_connection).not_to be_running
    expect(reported).to eq ["hook failed", "reporting failed"]

    dedicated_connection.start
    expect(dedicated_connection.post { |conn| conn.select_value("SELECT 1") }.value!).to eq 1
  end

  it 'keeps the connection when on_thread_error raises while reporting an error in a timer' do
    reported = Concurrent::Event.new
    allow(GoodJob).to receive(:on_thread_error).and_return(lambda do |_error|
      reported.set
      raise "reporting failed"
    end)
    calls = Concurrent::AtomicFixnum.new(0)
    dedicated_connection.every(0.05) { raise "timer failed" if calls.increment == 1 }

    expect do
      dedicated_connection.start
      expect(reported.wait(5)).to be true
      wait_until { expect(calls.value).to be > 1 }
    end.to output(/reporting failed.*timer failed/).to_stderr

    expect(dedicated_connection).to be_running
    expect(dedicated_connection.post { |conn| conn.select_value("SELECT 1") }.value!).to eq 1
  end

  it 'replaces a connection that faults while connecting' do
    stub_const('GoodJob::DedicatedConnection::RECONNECT_INTERVAL', 0.1)
    allow(GoodJob).to receive(:_on_thread_error)
    attempts = Concurrent::AtomicFixnum.new(0)
    connected = Concurrent::Event.new
    dedicated_connection.on_connect do
      raise ActiveRecord::ConnectionNotEstablished if attempts.increment == 1

      connected.set
    end
    dedicated_connection.start

    expect(connected.wait(5)).to be true
    expect(attempts.value).to eq 2
  end
end
