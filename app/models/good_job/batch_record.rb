# typed: true
# frozen_string_literal: true

require "active_job/arguments"
require "json"

module GoodJob
  class BatchRecord < BaseRecord
    include AdvisoryLockable
    include Filterable

    self.table_name = 'good_job_batches'
    self.implicit_order_column = 'created_at'

    has_many :jobs, class_name: 'GoodJob::Job', inverse_of: :batch, foreign_key: :batch_id, dependent: nil
    has_many :callback_jobs, class_name: 'GoodJob::Job', foreign_key: :batch_callback_id, dependent: nil # rubocop:disable Rails/InverseOf

    scope :finished, -> { where.not(finished_at: nil) }
    scope :discarded, -> { where.not(discarded_at: nil) }
    scope :not_discarded, -> { where(discarded_at: nil) }
    scope :succeeded, -> { finished.not_discarded }

    scope :finished_before, ->(timestamp) { where(arel_table['finished_at'].lteq(bind_value('finished_at', timestamp, ActiveRecord::Type::DateTime))) }

    alias_attribute :enqueued?, :enqueued_at
    alias_attribute :discarded?, :discarded_at
    alias_attribute :finished?, :finished_at

    # Whether the +jobs_finished_at+ column has been migrated.
    #: -> bool
    def self.jobs_finished_at_migrated?
      column_names.include?('jobs_finished_at')
    end

    # Whether the batch has finished and no jobs were discarded.
    # @return The finish time if the batch succeeded, otherwise a falsy value.
    #: -> (ActiveSupport::TimeWithZone | false | nil)
    def succeeded?
      !discarded? && finished?
    end

    # Wraps this record in a {GoodJob::Batch}.
    #: -> GoodJob::Batch
    def to_batch
      Batch.new(_record: self)
    end

    # Attributes for display in the Dashboard.
    # Properties are shown as raw JSON when they can't be deserialized.
    # @return Attribute values keyed by name, with +serialized_properties+ renamed to +properties+.
    #: -> Hash[String, untyped]
    def display_attributes
      display_properties = begin
        serialized_properties
      rescue ActiveJob::DeserializationError
        JSON.parse(read_attribute_before_type_cast(:serialized_properties))
      end

      attribute_names.to_h do |name|
        if name == "serialized_properties"
          ["properties", display_properties]
        else
          [name, self[name]]
        end
      end
    end

    # Marks the batch as finished when its jobs allow it, and enqueues the matching callback jobs.
    # @param discarded Whether a job's discard just marked the batch as discarded, so on_discard is due.
    # @param lock Whether to take an advisory lock on the batch.
    # @param check_discarded Whether to query for discarded jobs that the batch doesn't know about.
    #: (?discarded: bool, ?lock: bool, ?check_discarded: bool) -> void
    def _continue_discard_or_finish(discarded: false, lock: true, check_discarded: false)
      buffer = GoodJob::Adapter::InlineBuffer.capture do
        advisory_lock_maybe(lock) do
          reload

          if check_discarded && !discarded_at && jobs.discarded.exists?
            update(discarded_at: Time.current)
            discarded = true
          end

          if discarded
            discard_job_class = on_discard.presence&.constantize
            enqueue_callback_job(discard_job_class, :discard) if discard_job_class
          end

          if enqueued_at && !(self.class.jobs_finished_at_migrated? ? jobs_finished_at : finished_at) && jobs.where(finished_at: nil).none?
            self.class.jobs_finished_at_migrated? ? update(jobs_finished_at: Time.current) : update(finished_at: Time.current)

            success_job_class = on_success.presence&.constantize unless discarded_at
            enqueue_callback_job(success_job_class, :success) if success_job_class

            finish_job_class = on_finish.presence&.constantize
            enqueue_callback_job(finish_job_class, :finish) if finish_job_class
          end

          update(finished_at: Time.current) if !finished_at && self.class.jobs_finished_at_migrated? && jobs_finished? && callback_jobs.where(finished_at: nil).none?
        end
      end

      buffer.call
    end

    # Reopens the batch after its jobs were retried, so that it finishes and runs its callbacks again.
    # It stays discarded while any of its jobs is. The caller must hold the batch's lock.
    #: () -> void
    def _reopen_after_retry
      update_attributes = { finished_at: nil }
      update_attributes[:jobs_finished_at] = nil if self.class.jobs_finished_at_migrated?
      unless jobs.discarded.exists?
        discarded_at_will_change! # write it even if this instance is stale
        update_attributes[:discarded_at] = nil
      end
      update!(update_attributes)
    end

    class PropertySerializer
      # @param value Property value to serialize.
      # @return The serialized value.
      #: (untyped value) -> untyped
      def self.dump(value)
        ActiveJob::Arguments.serialize([value]).first
      end

      # @param value Serialized property value.
      # @return The deserialized value.
      #: (untyped value) -> untyped
      def self.load(value)
        ActiveJob::Arguments.deserialize([value]).first
      end
    end

    if Rails.gem_version < Gem::Version.new('7.1.0.alpha')
      # Positional coder argument; Sorbet only knows the Rails 7.1+ signature
      public_send(:serialize, :serialized_properties, PropertySerializer, default: -> { {} }) # rubocop:disable Style/SendWithLiteralMethodName
    else
      serialize :serialized_properties, coder: PropertySerializer, default: -> { {} }
    end
    alias_attribute :properties, :serialized_properties

    # @param value Batch properties.
    # @raise ArgumentError If the value is not a Hash.
    #: (untyped value) -> void
    def properties=(value)
      raise ArgumentError, "Properties must be a Hash" unless value.is_a?(Hash)

      self.serialized_properties = value
    end

    # Whether all of the batch's jobs have finished.
    # @return The time the jobs finished, or +nil+ if they have not.
    #: -> ActiveSupport::TimeWithZone?
    def jobs_finished?
      self.class.jobs_finished_at_migrated? ? jobs_finished_at : finished_at
    end

    # When all of the batch's jobs finished.
    # Uses +finished_at+ if the +jobs_finished_at+ column has not been migrated.
    #: -> ActiveSupport::TimeWithZone?
    def jobs_finished_at
      self.class.jobs_finished_at_migrated? ? self[:jobs_finished_at] : self[:finished_at]
    end

    private

    # Inserts the callback job inside the batch's transaction, ignoring enqueue_after_transaction_commit,
    # so the batch can't be marked finished before its callback jobs exist. Enqueue callbacks still run.
    # @param job_class Job class to enqueue.
    # @param event Batch event passed to the job, such as +:finish+.
    #: (singleton(ActiveJob::Base) job_class, Symbol event) -> void
    def enqueue_callback_job(job_class, event)
      Batch.within_thread(batch_id: nil, batch_callback_id: id) do
        GoodJob::Adapter._immediate_enqueue(job_class.new(to_batch, { event: event }), priority: callback_priority, queue: callback_queue_name)
      end
    end

    # Runs the block, inside a transaction with an advisory lock if +value+ is true.
    # @param value Whether to take the lock.
    # @yield Block to run.
    #: (bool value) { () -> void } -> void
    def advisory_lock_maybe(value, &block)
      if value
        transaction { with_advisory_lock(function: "pg_advisory_xact_lock", &block) }
      else
        yield
      end
    end
  end
end

ActiveSupport.run_load_hooks(:good_job_batch_record, GoodJob::BatchRecord)
