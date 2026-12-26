# typed: true
# frozen_string_literal: true

module GoodJob # :nodoc:
  class Execution < BaseRecord
    include ErrorEvents
    include FilteredArguments

    self.table_name = 'good_job_executions'
    self.implicit_order_column = 'created_at'

    belongs_to :job, class_name: 'GoodJob::Job', foreign_key: 'active_job_id', primary_key: 'id', inverse_of: :executions, optional: true

    scope :finished, -> { where.not(finished_at: nil) }

    alias_attribute :performed_at, :created_at

    # TODO: Remove when support for Rails 6.1 is dropped
    if ActiveJob.version.canonical_segments.take(2) == [6, 1]
      # The execution duration, cast to a Duration on Rails 6.1.
      #: -> ActiveSupport::Duration?
      def duration
        value = read_attribute(:duration)
        return value if value.nil? || value.is_a?(::ActiveSupport::Duration)

        value.to_f.seconds
      end
    end

    # The 1-based attempt number of this execution.
    #: -> Integer
    def number
      serialized_params.fetch('executions', 0) + 1
    end

    # Time between when this job was expected to run and when it started running
    # @return Seconds of latency.
    #: -> Float?
    def queue_latency
      created_at - scheduled_at
    end

    # Monotonic time between when this job started and finished
    #: -> ActiveSupport::Duration?
    def runtime_latency
      duration
    end

    # The time of the most recent status change.
    #: -> ActiveSupport::TimeWithZone?
    def last_status_at
      finished_at || created_at
    end

    # The status of this execution.
    # @return One of +:discarded+, +:retried+, +:succeeded+ or +:running+.
    #: -> Symbol
    def status
      if finished_at.present?
        if error.present? && job&.finished_at.present?
          :discarded
        elsif error.present?
          :retried
        else
          :succeeded
        end
      else
        :running
      end
    end

    # How long the execution ran before it was interrupted.
    # @return Seconds, or +nil+ if the execution was not interrupted.
    #: -> Float?
    def interrupted_duration
      interrupted_at = finished_at
      started_at = performed_at
      return unless error_event == "interrupted" && interrupted_at && started_at

      interrupted_at - started_at
    end

    # Serialized params for display, with filtered arguments and execution attributes.
    #: -> Hash[untyped, untyped]
    def display_serialized_params
      serialized_params.merge({
                                "arguments" => display_arguments,
                                _good_job_execution: attributes.except('serialized_params'),
                              })
    end

    # The error backtrace with framework lines removed.
    #: -> Array[String]
    def filtered_error_backtrace
      Rails.backtrace_cleaner.clean(error_backtrace || [])
    end
  end
end

ActiveSupport.run_load_hooks(:good_job_execution, GoodJob::Execution)
