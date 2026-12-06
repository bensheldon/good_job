# typed: true
# frozen_string_literal: true

require 'active_support/core_ext/module/attribute_accessors_per_thread'

module GoodJob
  module Bulk
    Error = Class.new(StandardError)

    # @!attribute [rw] current_buffer
    #   @!scope class
    #   Current buffer of jobs to be enqueued.
    #   @return [GoodJob::Bulk::Buffer, nil]
    thread_mattr_accessor :current_buffer

    # Capture jobs to a buffer. Pass either a block, or specific Active Jobs to be buffered.
    # @param active_jobs Active Jobs to be buffered.
    # @param queue_adapter Queue adapter to use instead of each job's own adapter.
    # @yield Jobs enqueued in the block are buffered.
    # @return The ActiveJob instances that have been buffered; nil if no active buffer
    #: (?(ActiveJob::Base | Array[ActiveJob::Base])? active_jobs, ?queue_adapter: untyped) ?{ () -> void } -> (Array[ActiveJob::Base] | bool)?
    def self.capture(active_jobs = nil, queue_adapter: nil, &block)
      raise(ArgumentError, "Use either the block form or the argument form, not both") if block && active_jobs

      if block
        buffer = Buffer.new
        buffer.capture(&block)
        buffer.active_jobs
      elsif current_buffer
        current_buffer&.add(active_jobs, queue_adapter: queue_adapter)
      end
    end

    # Capture jobs to a buffer and enqueue them all at once; or enqueue the current buffer.
    # @param active_jobs Active Jobs to be enqueued.
    # @yield Jobs enqueued in the block are buffered, then enqueued together.
    # @return The ActiveJob instances that have been captured; check provider_job_id to confirm enqueued.
    #: (?(ActiveJob::Base | Array[ActiveJob::Base])? active_jobs) ?{ () -> void } -> Array[ActiveJob::Base]?
    def self.enqueue(active_jobs = nil, &block)
      raise(ArgumentError, "Use either the block form or the argument form, not both") if block && active_jobs

      buffer = Buffer.new
      if block
        buffer.capture(&block)
        buffer.enqueue
        buffer.active_jobs
      elsif active_jobs.present?
        buffer.add(active_jobs)
        buffer.enqueue
        buffer.active_jobs
      elsif current_buffer.present?
        current_buffer.enqueue
        current_buffer.active_jobs
      end
    end

    # Temporarily unset the current buffer; used to enqueue buffered jobs.
    # @yield Code that runs without a current buffer.
    #: { () -> void } -> void
    def self.unbuffer(&block)
      original_buffer = current_buffer
      self.current_buffer = nil
      yield
    ensure
      self.current_buffer = original_buffer
    end

    # Collects Active Jobs and their queue adapters so they can be enqueued together.
    class Buffer
      #: -> void
      def initialize
        @values = []
      end

      # Make this the current buffer while the block runs.
      # @yield Jobs enqueued in the block are added to this buffer.
      #: { () -> void } -> void
      def capture(&block)
        original_buffer = Bulk.current_buffer
        Bulk.current_buffer = self
        yield
      ensure
        Bulk.current_buffer = original_buffer
      end

      # Add Active Jobs to the buffer.
      # @param active_jobs Active Jobs to add.
      # @param queue_adapter Queue adapter to use instead of each job's own adapter.
      # @raise [ArgumentError] if a value is not an Active Job.
      # @raise [GoodJob::Bulk::Error] if a job has no queue adapter.
      #: (untyped active_jobs, ?queue_adapter: untyped) -> bool
      def add(active_jobs, queue_adapter: nil)
        new_pairs = Array(active_jobs).map do |active_job|
          raise ArgumentError, "Expected an ActiveJob::Base instance, got #{active_job.class}" unless active_job.is_a?(ActiveJob::Base)

          adapter = queue_adapter || active_job.class.queue_adapter
          raise Error, "Jobs must have a Queue Adapter" unless adapter

          [active_job, adapter]
        end
        @values.append(*new_pairs)

        true
      end

      # Enqueue all buffered jobs, in bulk where the queue adapter allows it.
      #: -> void
      def enqueue
        Bulk.unbuffer do
          active_jobs_by_queue_adapter.each do |adapter, jobs|
            jobs = jobs.reject(&:provider_job_id) # Do not re-enqueue already enqueued jobs

            if adapter.respond_to?(:enqueue_all)
              unbulkable_jobs, bulkable_jobs = jobs.partition do |job|
                job.try(:good_job_enqueue_concurrency_controlled?)
              end
              adapter.enqueue_all(bulkable_jobs) if bulkable_jobs.any?
              ActiveSupport::Notifications.instrument("enqueue_jobs_individually.good_job", { jobs: unbulkable_jobs }) if unbulkable_jobs.any?
            else
              unbulkable_jobs = jobs
            end

            unbulkable_jobs.each do |job|
              job.enqueue
            rescue GoodJob::ActiveJobExtensions::Concurrency::ConcurrencyExceededError
              # ignore
            end
          end
        end
      end

      # Buffered Active Jobs grouped by their queue adapter.
      #: -> Hash[untyped, Array[ActiveJob::Base]]
      def active_jobs_by_queue_adapter
        @values.each_with_object({}) do |(job, adapter), memo|
          memo[adapter] ||= []
          memo[adapter] << job
        end
      end

      # Buffered Active Jobs.
      #: -> Array[ActiveJob::Base]
      def active_jobs
        @values.map(&:first)
      end
    end
  end
end
