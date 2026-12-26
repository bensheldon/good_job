# typed: true
# frozen_string_literal: true

require 'concurrent/executor/executor_service'
require "concurrent/executor/thread_pool_executor"

module GoodJob
  class SharedExecutor
    # Allow posting tasks directly to instances
    include Concurrent::ExecutorService

    MAX_THREADS = 2

    include InstanceRegistry

    attr_reader :executor

    #: -> void
    def initialize
      @mutex = Mutex.new

      register_instance
    end

    # Post a task to the executor, creating the executor if it is not running.
    # @param args Arguments passed to the task.
    # @yield The task to run.
    # @return Whether the task was accepted, or +nil+ if there is no executor.
    #: (*untyped args) { (*untyped) -> void } -> bool?
    def post(*args, &task)
      unless running?
        @mutex.synchronize do
          next if running?

          create_executor
        end
      end

      @executor&.post(*args, &task)
    end

    # Whether the executor is running.
    #: -> bool?
    def running?
      @executor&.running?
    end

    # Tests whether the scheduler is shutdown and no tasks are running.
    #: -> bool?
    def shutdown?
      @executor.nil? || (@executor.shutdown? && !@executor.shuttingdown?)
    end

    # Shut down the SharedExecutor.
    # Use {#shutdown?} to determine whether threads have stopped.
    # @param timeout Seconds to wait for active threads.
    #   * +nil+, the scheduler will trigger a shutdown but not wait for it to complete.
    #   * +-1+, the scheduler will wait until the shutdown is complete.
    #   * +0+, the scheduler will immediately shutdown and stop any threads.
    #   * A positive number will wait that many seconds before stopping any remaining active threads.
    #: (?timeout: Numeric?) -> void
    def shutdown(timeout: -1)
      return if @executor.nil? || (@executor.shutdown? && !@executor.shuttingdown?)

      @executor.shutdown if @executor.running?

      if @executor.shuttingdown? && timeout # rubocop:disable Style/GuardClause
        executor_wait = timeout.negative? ? nil : timeout
        return if @executor.wait_for_termination(executor_wait)

        @executor.kill
        @executor.wait_for_termination
      end
    end

    # Restart the SharedExecutor.
    # @param timeout Seconds to wait for active threads; shares same values as {#shutdown}.
    #: (?timeout: Numeric?) -> void
    def restart(timeout: -1)
      shutdown(timeout: timeout) if running?
      create_executor
    end

    private

    #: -> void
    def create_executor
      register_instance
      @executor = Concurrent::ThreadPoolExecutor.new(
        # On JRuby, a Java thread pool with an unbounded queue never grows beyond min_threads (except to a single
        # thread from 0), and the Notifier's listen loop occupies a thread for as long as it runs.
        min_threads: MAX_THREADS,
        max_threads: MAX_THREADS,
        auto_terminate: true,
        idletime: 60,
        max_queue: 0,
        fallback_policy: :discard
      )
    end
  end
end
