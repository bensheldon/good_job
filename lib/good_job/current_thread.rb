# typed: true
# frozen_string_literal: true

require 'active_support/core_ext/module/attribute_accessors_per_thread'

module GoodJob
  # Thread-local attributes for passing values from Instrumentation.
  # (Cannot use ActiveSupport::CurrentAttributes because ActiveJob resets it)
  module CurrentThread
    # Resettable accessors for thread-local values.
    ACCESSORS = %i[
      active_job
      cron_at
      cron_key
      error_on_discard
      error_on_retry
      error_on_retry_stopped
      job
      execution_interrupted
      retried_job
      retry_now
    ].freeze

    # @!attribute [rw] active_job
    #   @!scope class
    #   Active Job
    #   @return [ActiveJob::Base, nil]
    thread_mattr_accessor :active_job

    # @!attribute [rw] cron_at
    #   @!scope class
    #   Cron At
    #   @return [DateTime, nil]
    thread_mattr_accessor :cron_at

    # @!attribute [rw] cron_key
    #   @!scope class
    #   Cron Key
    #   @return [String, nil]
    thread_mattr_accessor :cron_key

    # @!attribute [rw] error_on_discard
    #   @!scope class
    #   Error captured by discard_on
    #   @return [Exception, nil]
    thread_mattr_accessor :error_on_discard

    # @!attribute [rw] error_on_retry
    #   @!scope class
    #   Error captured by retry_on
    #   @return [Exception, nil]
    thread_mattr_accessor :error_on_retry

    # @!attribute [rw] error_on_retry_stopped
    #   @!scope class
    #   Error captured by retry_stopped
    #   @return [Exception, nil]
    thread_mattr_accessor :error_on_retry_stopped

    # @!attribute [rw] job
    #   @!scope class
    #   Execution
    #   @return [GoodJob::Job, nil]
    thread_mattr_accessor :job

    # @!attribute [rw] execution_interrupted
    #   @!scope class
    #   Execution Interrupted
    #   @return [Boolean, nil]
    thread_mattr_accessor :execution_interrupted

    # @!attribute [rw] retried_job
    #   @!scope class
    #   Execution Retried
    #   @return [GoodJob::Job, nil]
    thread_mattr_accessor :retried_job

    # @!attribute [rw] retry_now
    #   @!scope class
    #   Execution Retried
    #   @return [Boolean, nil]
    thread_mattr_accessor :retry_now

    # Resets attributes
    # @param values Values to assign, keyed by accessor name.
    #: (?Hash[Symbol, untyped] values) -> void
    def self.reset(values = {})
      ACCESSORS.each do |accessor|
        send(:"#{accessor}=", values[accessor])
      end
    end

    # Exports values to hash
    #: -> Hash[Symbol, untyped]
    def self.to_h
      ACCESSORS.index_with do |accessor|
        send(accessor)
      end
    end

    # @return UUID of the currently executing GoodJob::Job
    #: -> String?
    def self.active_job_id
      job&.active_job_id
    end

    # @return Current process ID
    #: -> Integer
    def self.process_id
      ::Process.pid
    end

    # @return Current thread name
    #: -> String
    def self.thread_name
      (Thread.current.name.presence || Thread.current.object_id).to_s
    end

    # Wrap the yielded block with CurrentThread values and reset after the block
    # @yield Block to run. It receives this module.
    #: [T] { (singleton(GoodJob::CurrentThread)) -> T } -> T
    def self.within(&block)
      original_values = to_h
      begin
        yield(self)
      ensure
        reset(original_values)
      end
    end
  end
end
