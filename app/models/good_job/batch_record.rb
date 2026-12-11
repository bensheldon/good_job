# typed: true
# frozen_string_literal: true

require 'active_job/arguments'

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

    def self.jobs_finished_at_migrated?
      column_names.include?('jobs_finished_at')
    end

    # Whether the batch has finished and no jobs were discarded
    # @return [Boolean]
    def succeeded?
      !discarded? && finished?
    end

    def to_batch
      Batch.new(_record: self)
    end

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

    def _continue_discard_or_finish(job = nil, lock: true)
      job_discarded = job && job.finished_at.present? && job.error.present?
      buffer = GoodJob::Adapter::InlineBuffer.capture do
        advisory_lock_maybe(lock) do
          reload
          # The batch isn't finished until its callback jobs finish. A callback job enqueued in this pass
          # may not be inserted until after commit, so leave finishing to the callback job.
          callbacks_pending = false

          if job_discarded && !discarded_at
            update(discarded_at: Time.current)

            discard_job_class = on_discard.presence&.constantize
            callbacks_pending = true if discard_job_class && enqueue_callback_job(discard_job_class, :discard)
          end

          if enqueued_at && !(self.class.jobs_finished_at_migrated? ? jobs_finished_at : finished_at) && jobs.where(finished_at: nil).none?
            self.class.jobs_finished_at_migrated? ? update(jobs_finished_at: Time.current) : update(finished_at: Time.current)

            success_job_class = on_success.presence&.constantize unless discarded_at
            callbacks_pending = true if success_job_class && enqueue_callback_job(success_job_class, :success)

            finish_job_class = on_finish.presence&.constantize
            callbacks_pending = true if finish_job_class && enqueue_callback_job(finish_job_class, :finish)
          end

          update(finished_at: Time.current) if !callbacks_pending && !finished_at && self.class.jobs_finished_at_migrated? && jobs_finished? && callback_jobs.where(finished_at: nil).none?
        end
      end

      buffer.call
    end

    class PropertySerializer
      def self.dump(value)
        ActiveJob::Arguments.serialize([value]).first
      end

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

    def properties=(value)
      raise ArgumentError, "Properties must be a Hash" unless value.is_a?(Hash)

      self.serialized_properties = value
    end

    def jobs_finished?
      self.class.jobs_finished_at_migrated? ? jobs_finished_at : finished_at
    end

    def jobs_finished_at
      self.class.jobs_finished_at_migrated? ? self[:jobs_finished_at] : self[:finished_at]
    end

    private

    # Enqueues a batch callback job. Returns whether the callback job was enqueued or will be after commit.
    # A deferred enqueue holds the batch's advisory lock (session-level, so Active Job doesn't defer it
    # again) so that a concurrent update can't finish the batch before the callback job is inserted.
    # If a deferred enqueue is halted, re-checks whether the batch can finish without it.
    def enqueue_callback_job(job_class, event)
      return perform_callback_job_later(job_class, event) unless Job.enqueue_after_commit?(job_class)

      ActiveRecord.after_all_transactions_commit do
        enqueued = with_advisory_lock(function: "pg_advisory_lock") { perform_callback_job_later(job_class, event) }
        _continue_discard_or_finish unless enqueued
      end
      true
    end

    def perform_callback_job_later(job_class, event)
      Batch.within_thread(batch_id: nil, batch_callback_id: id) do
        job_class.set(priority: callback_priority, queue: callback_queue_name).perform_later(to_batch, { event: event })
      end.present?
    end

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
