# typed: true
# frozen_string_literal: true

module GoodJob
  # Stores the results of job execution
  class ExecutionResult
    # @return [ActiveJob::Base, nil]
    attr_reader :active_job
    # @return [Object, nil]
    attr_reader :value
    # @return [Exception, nil]
    attr_reader :handled_error
    # @return [Exception, nil]
    attr_reader :unhandled_error
    # @return [Symbol, nil]
    attr_reader :error_event
    # @return [Boolean, nil]
    attr_reader :unexecutable
    # @return [GoodJob::Job, nil]
    attr_reader :retried_job

    # @param value Value returned by the job.
    # @param active_job The Active Job instance that ran.
    # @param handled_error Error that was handled by the job's retry or discard logic.
    # @param unhandled_error Error that was raised out of the job.
    # @param error_event Kind of error event, such as +:retried+ or +:discarded+.
    # @param unexecutable Whether the job could not be run.
    # @param retried_job The new job record created by a retry.
    #: (value: untyped, ?active_job: ActiveJob::Base?, ?handled_error: Exception?, ?unhandled_error: Exception?,
    #|  ?error_event: Symbol?, ?unexecutable: bool?, ?retried_job: GoodJob::Job?) -> void
    def initialize(value:, active_job: nil, handled_error: nil, unhandled_error: nil, error_event: nil, unexecutable: nil, retried_job: nil)
      @value = value
      @active_job = active_job
      @handled_error = handled_error
      @unhandled_error = unhandled_error
      @error_event = error_event
      @unexecutable = unexecutable
      @retried_job = retried_job
    end

    # Whether the job finished without errors and without being retried.
    #: -> bool
    def succeeded?
      !(handled_error || unhandled_error || unexecutable || retried?)
    end

    # Whether the job was retried.
    #: -> bool
    def retried?
      retried_job.present?
    end
  end
end
