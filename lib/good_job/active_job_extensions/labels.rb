# typed: true
# frozen_string_literal: true

module GoodJob
  module ActiveJobExtensions
    # Adds labels to jobs. Labels can be set on the job class or when enqueuing a job.
    # @requires_ancestor: ActiveJob::Base
    # @requires_ancestor: GoodJob::ActiveJobExtensions::Labels::Prepends
    module Labels
      extend ActiveSupport::Concern

      # Methods prepended to the job class so they can call +super+.
      # @requires_ancestor: ActiveJob::Base
      # @requires_ancestor: GoodJob::ActiveJobExtensions::Labels
      module Prepends
        # Applies labels from the +good_job_labels+ option, then enqueues the job.
        # @param options Enqueue options.
        #: (?Hash[Symbol, untyped] options) -> untyped
        def enqueue(options = {})
          self.good_job_labels = _good_job_with_applied_labels(Array(options[:good_job_labels])) if options.key?(:good_job_labels)
          super
        end

        # Restores labels from the serialized job data.
        # @param job_data Serialized job data.
        #: (Hash[String, untyped] job_data) -> void
        def deserialize(job_data)
          super
          self.good_job_labels = job_data.delete("good_job_labels")&.dup || []
        end

        private

        # Class-level labels may be Lambdas/Procs, invoked in the context of the job.
        #: -> Array[untyped]
        def _good_job_default_labels
          job_class = self.class #: as untyped
          labels = Array(job_class.good_job_labels).filter_map do |label|
            label.respond_to?(:call) ? instance_exec(&label) : label
          end
          _good_job_with_applied_labels(labels)
        end

        # Adds the labels applied by the job class's concurrency rules.
        # @param labels Labels to add to.
        #: (Array[untyped] labels) -> Array[untyped]
        def _good_job_with_applied_labels(labels)
          job_class = self.class #: as untyped
          return labels unless job_class.respond_to?(:good_job_concurrency_rules)

          applied_labels = Array(job_class.good_job_concurrency_rules).filter_map { |rule| rule.applied_label(self) }
          (labels + applied_labels).uniq
        end
      end

      included do
        #: self as singleton(ActiveJob::Base)
        prepend Prepends

        class_attribute :good_job_labels, instance_accessor: false, instance_predicate: false, default: []
      end

      # Sets the labels for this job.
      #: Array[untyped]?
      attr_writer :good_job_labels

      # Default labels are resolved on first read rather than when the job is initialized,
      # because Active Job initializes jobs without their arguments when deserializing them.
      #: -> Array[untyped]
      def good_job_labels
        @good_job_labels = _good_job_default_labels if @good_job_labels.nil?
        @good_job_labels
      end
    end
  end
end
