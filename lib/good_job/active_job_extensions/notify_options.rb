# typed: true
# frozen_string_literal: true

module GoodJob
  module ActiveJobExtensions
    # Allows configuring whether GoodJob should emit a NOTIFY event when a job is enqueued.
    # Configuration will apply either globally to the Job Class, or individually to jobs
    # on initial enqueue and subsequent retries.
    #
    # @example
    #   # Include the concern to your job class:
    #   class MyJob < ApplicationJob
    #     include GoodJob::ActiveJobExtensions::NotifyOptions
    #     self.good_job_notify = false
    #   end
    #
    #   # Or, configure jobs individually to not notify:
    #   MyJob.set(good_job_notify: false).perform_later
    #
    # @requires_ancestor: ActiveJob::Base
    module NotifyOptions
      extend ActiveSupport::Concern

      # Methods prepended to the job class so they can call +super+.
      # @requires_ancestor: ActiveJob::Base
      # @requires_ancestor: GoodJob::ActiveJobExtensions::NotifyOptions
      module Prepends
        # Applies the +good_job_notify+ option, then enqueues the job.
        # @param options Enqueue options.
        #: (?Hash[Symbol, untyped] options) -> untyped
        def enqueue(options = {})
          self.good_job_notify = options[:good_job_notify] if options.key?(:good_job_notify)
          super
        end

        # Adds +good_job_notify+ to the serialized job data when it is set.
        #: -> Hash[String, untyped]
        def serialize
          super.tap do |job_data|
            # Only serialize the value if present to reduce the size of the serialized job
            job_data["good_job_notify"] = good_job_notify unless good_job_notify.nil?
          end
        end

        # Restores +good_job_notify+ from the serialized job data.
        # @param job_data Serialized job data.
        #: (Hash[String, untyped] job_data) -> void
        def deserialize(job_data)
          super
          self.good_job_notify = job_data["good_job_notify"]
        end
      end

      included do
        #: self as singleton(ActiveJob::Base)
        prepend Prepends

        class_attribute :good_job_notify, instance_accessor: false, instance_predicate: false, default: nil
      end

      # Whether to send a NOTIFY event when this job is enqueued.
      # +nil+ uses the job class's setting.
      #: bool?
      attr_accessor :good_job_notify
    end
  end
end
