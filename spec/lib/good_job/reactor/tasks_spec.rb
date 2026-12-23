# frozen_string_literal: true

require 'rails_helper'

RSpec.describe GoodJob::Reactor::Resource do # rubocop:disable RSpec/SpecFilePathFormat
  include ReactorSpecHelpers

  it 'passes the Resource to a posted task' do
    connection_resource = fake_resource
    reactor.start

    expect(connection_resource.post { |r| r }.value!).to be connection_resource
    expect(connection_resource.post { |r| r.value.id }.value!).to eq 1
  end

  it 'records the generation results ran on' do
    connection_resource = fake_resource
    reactor.start
    result = connection_resource.post { :ok }

    expect(result.value!.then { result.generation.value.id }).to eq 1
  end

  it 'returns errors in tasks in the result' do
    connection_resource = fake_resource
    reactor.start
    result = connection_resource.post { raise ArgumentError, "bad job" }

    expect(result).to be_failed
    expect(result.error.message).to eq "bad job"
  end

  it 'wraps posts, watchers and timers with around_task' do
    connection_resource = fake_resource
    wrapped = Queue.new
    connection_resource.around_task do |task, generation|
      wrapped << generation.value.id
      task.call
    end
    connection_resource.every(10) { :tick }
    reactor.start

    connection_resource.post { :post }.value!
    expect(ReactorSpecHelpers.pop_within(wrapped, 2)).to eq 1

    watched = Queue.new
    on_loop do
      generation = connection_resource.current_generation
      generation.watch(generation.value.reader) { |g| watched << g.value.reader.read_nonblock(10) }
    end
    connections.first.writer.write("notify")
    expect(ReactorSpecHelpers.pop_within(watched, 2)).to eq "notify"
    expect(ReactorSpecHelpers.pop_within(wrapped, 2)).to eq 1

    advance(10)
    expect(ReactorSpecHelpers.pop_within(wrapped, 2)).to eq 1
  end

  it 'lets around_task fault the generation' do
    connection_resource = fake_resource(on_fault: ->(*_args) { 5 })
    connection_resource.around_task do |task, generation|
      task.call
    rescue IOError => e
      generation.fault(e)
      raise
    end
    reactor.start

    result = connection_resource.post { raise IOError, "connection lost" }
    settle

    expect(result).to be_failed
    expect(log).to include [:finish, 1]
    advance(5)
    expect(connection_resource.post { |r| r.value.id }.value!).to eq 2
  end

  it 'skips a task not run by around_task' do
    connection_resource = fake_resource
    connection_resource.around_task do |task, generation|
      next generation.fault(IOError.new("connection is not active")) unless generation.value.open?

      task.call
    end
    reactor.start
    connections.first.close

    expect(connection_resource.post { :never }).to be_skipped
  end

  it "sends watcher errors to the generation's on_error" do
    connection_resource = fake_resource
    errors = Queue.new
    reactor.start
    on_loop do
      generation = connection_resource.current_generation
      generation.on_error { |error| errors << error }
      generation.watch(generation.value.reader) { raise "dispatch failed" }
    end
    connections.first.writer.write("x")

    expect(ReactorSpecHelpers.pop_within(errors, 2).message).to eq "dispatch failed"
  end

  it 'stops generation watchers when finished' do
    connection_resource = fake_resource(retirement_age: 60)
    seen = []
    reactor.start
    on_loop do
      generation = connection_resource.current_generation
      generation.every(10) { |g| seen << g.value.id }
    end
    advance(10)
    advance(50)
    advance(10)

    expect(seen.uniq).to eq [1]
  end

  it 'runs recurring tasks on whichever generation is current' do
    connection_resource = fake_resource(retirement_age: 60)
    seen = []
    connection_resource.every(25) { |r| seen << r.value.id }
    reactor.start
    3.times { advance(25) }

    expect(seen).to eq [1, 1, 2]
  end
end
