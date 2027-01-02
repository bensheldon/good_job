# typed: true
# frozen_string_literal: true

module GoodJob
  # Active Record model that represents an +ActiveJob+ job.
  class Job < BaseRecord
    include AdvisoryLockable
    include Job::Lockable
    include ErrorEvents
    include FilteredArguments
    include Filterable
    include Reportable

    # Raised if something attempts to execute a previously completed Execution again.
    PreviouslyPerformedError = Class.new(StandardError)

    # String separating Error Class from Error Message
    ERROR_MESSAGE_SEPARATOR = ": "

    # ActiveJob jobs without a +queue_name+ attribute are placed on this queue.
    DEFAULT_QUEUE_NAME = 'default'
    # ActiveJob jobs without a +priority+ attribute are given this priority.
    DEFAULT_PRIORITY = 0

    # Raised when an inappropriate action is applied to a Job based on its state.
    ActionForStateMismatchError = Class.new(StandardError)
    # Raised when GoodJob is not configured as the Active Job Queue Adapter
    AdapterNotGoodJobError = Class.new(StandardError)
    # Attached to a Job's Execution when the Job is discarded.
    DiscardJobError = Class.new(StandardError)
    # Raised when Active Job data cannot be deserialized
    ActiveJobDeserializationError = Class.new(StandardError)

    self.table_name = 'good_jobs'
    self.advisory_lockable_column = 'id'
    self.implicit_order_column = 'created_at'
    self.ignored_columns += %w[is_discrete retried_good_job_id]

    # Reads and writes the integer +lock_type+ column as a lock type name.
    module LockTypeAccessor
      LOCK_TYPES = { "advisory" => 0, "skiplocked" => 1, "hybrid" => 2 }.freeze

      # Define +lock_types+ on the including class.
      # @param klass The including class.
      #: (Class klass) -> void
      def self.included(klass)
        klass.define_singleton_method(:lock_types) { LockTypeAccessor::LOCK_TYPES }
      end

      # The lock type name, or +nil+ if the column does not exist or is not set.
      #: -> String?
      def lock_type
        return nil unless has_attribute?(:lock_type)

        LockTypeAccessor::LOCK_TYPES.key(read_attribute(:lock_type))
      end

      # Set the lock type.
      # @param value Lock type name, or its integer value.
      #: ((String | Symbol | Integer)? value) -> void
      def lock_type=(value)
        return unless has_attribute?(:lock_type)

        write_attribute(:lock_type, case value
                                    when Symbol then LockTypeAccessor::LOCK_TYPES[value.to_s]
                                    when String then LockTypeAccessor::LOCK_TYPES[value]
                                    else value
                                    end)
      end
    end
    include LockTypeAccessor

    define_model_callbacks :perform
    define_model_callbacks :perform_unlocked, only: :after

    set_callback :perform, :around, :reset_batch_values
    set_callback :perform_unlocked, :after, :continue_discard_or_finish_batch

    belongs_to :batch, class_name: 'GoodJob::BatchRecord', inverse_of: :jobs, optional: true
    belongs_to :callback_batch, class_name: 'GoodJob::BatchRecord', foreign_key: :batch_callback_id, inverse_of: :callback_jobs, optional: true
    belongs_to :locked_by_process, class_name: "GoodJob::Process", foreign_key: :locked_by_id, inverse_of: :locked_jobs, optional: true
    has_many :executions, class_name: 'GoodJob::Execution', foreign_key: 'active_job_id', primary_key: "id", inverse_of: :job, dependent: :delete_all
    has_many :concurrency_claims, class_name: 'GoodJob::ConcurrencyClaim', primary_key: :id, inverse_of: false, dependent: nil

    before_create ->(job) { job.id = job.active_job_id }, if: -> { active_job_id.present? }

    # Get Jobs finished before the given timestamp.
    # @!method finished_before(timestamp)
    # @!scope class
    # @param timestamp (DateTime, Time)
    # @return [ActiveRecord::Relation]
    scope :finished_before, ->(timestamp) { where(arel_table['finished_at'].lteq(bind_value('finished_at', timestamp, ActiveRecord::Type::DateTime))) }

    # First execution will run in the future
    scope :scheduled, -> { where(finished_at: nil).where(arel_table['scheduled_at'].gt(bind_value('scheduled_at', Time.current, ActiveRecord::Type::DateTime))).where(params_execution_count.lt(2)) }
    # Execution errored, will run in the future
    scope :retried, -> { where(finished_at: nil).where(arel_table['scheduled_at'].gt(bind_value('scheduled_at', Time.current, ActiveRecord::Type::DateTime))).where(params_execution_count.gt(1)) }
    # Immediate/Scheduled time to run has passed, waiting for an available thread run
    scope :queued, -> { where(performed_at: nil, finished_at: nil).where(arel_table['scheduled_at'].lteq(bind_value('scheduled_at', Time.current, ActiveRecord::Type::DateTime))) }
    # Advisory locked and executing
    scope :running, -> { where.not(performed_at: nil).where(finished_at: nil) }
    # Finished executing (succeeded or discarded)
    scope :finished, -> { where.not(finished_at: nil) }
    # Completed executing successfully
    scope :succeeded, -> { finished.where(error: nil) }
    # Errored but will not be retried
    scope :discarded, -> { finished.where.not(error: nil) }

    # With a given class name
    # @!method job_class(name)
    # @!scope class
    # @param name [String] Job class name
    # @return [ActiveRecord::Relation]
    scope :job_class, ->(name) { where(params_job_class.eq(name)) }

    # Get jobs with given ActiveJob ID
    # @!method active_job_id(active_job_id)
    # @!scope class
    # @param active_job_id [String]
    #   ActiveJob ID
    # @return [ActiveRecord::Relation]
    scope :active_job_id, ->(active_job_id) { where(active_job_id: active_job_id) }

    # Get jobs that have not yet finished (succeeded or discarded).
    # @!method unfinished
    # @!scope class
    # @return [ActiveRecord::Relation]
    scope :unfinished, -> { where(finished_at: nil) }

    # Get jobs that are not scheduled for a later time than now (i.e. jobs that
    # are not scheduled or scheduled for earlier than the current time).
    # @!method only_scheduled
    # @!scope class
    # @return [ActiveRecord::Relation]
    scope :only_scheduled, -> { where(arel_table['scheduled_at'].lteq(bind_value('scheduled_at', DateTime.current, ActiveRecord::Type::DateTime))) }

    # Exclude jobs that are paused via queue_name or job_class.
    # Only applies when enable_pauses configuration is true.
    # @!method exclude_paused
    # @!scope class
    # @return [ActiveRecord::Relation]
    scope :exclude_paused, lambda {
      return all unless GoodJob.configuration.enable_pauses

      paused_query = GoodJob::Setting.where(key: GoodJob::Setting::PAUSES)
      paused_queues_query = paused_query.select("jsonb_array_elements_text(value->'queues')")
      paused_job_classes_query = paused_query.select("jsonb_array_elements_text(value->'job_classes')")
      paused_labels_query = paused_query.select("jsonb_array_elements_text(value->'labels')")

      where.not(queue_name: paused_queues_query)
           .where.not(job_class: paused_job_classes_query)
           .where(
             Arel::Nodes::Not.new(
               Arel::Nodes::NamedFunction.new(
                 "COALESCE", [
                   Arel::Nodes::InfixOperation.new('&&', arel_table['labels'], Arel::Nodes::NamedFunction.new('ARRAY', [paused_labels_query.arel])),
                   Arel::Nodes::SqlLiteral.new('FALSE'),
                 ]
               )
             )
           )
    }

    # Order jobs by priority (highest priority first).
    # @!method priority_ordered
    # @!scope class
    # @return [ActiveRecord::Relation]
    scope :priority_ordered, -> { order('priority ASC NULLS LAST') }

    # Order jobs by created_at, for first-in first-out
    # @!method creation_ordered
    # @!scope class
    # @return [ActiveRecord:Relation]
    scope :creation_ordered, -> { order(created_at: :asc) }

    # Order jobs for de-queueing
    # @!method dequeueing_ordered(parsed_queues)
    # @!scope class
    # @param parsed_queues [Hash]
    #   optional output of .queue_parser, parsed queues, will be used for
    #   ordered queues.
    # @return [ActiveRecord::Relation]
    scope :dequeueing_ordered, (lambda do |parsed_queues|
      relation = self
      relation = relation.queue_ordered(parsed_queues[:include]) if parsed_queues && parsed_queues[:ordered_queues] && parsed_queues[:include]

      relation = if GoodJob.configuration.dequeue_query_sort == :scheduled_at
                   relation.priority_ordered.schedule_ordered.order(:id)
                 else
                   relation.priority_ordered.creation_ordered
                 end

      relation
    end)

    # Order jobs in order of queues in array param
    # @!method queue_ordered(queues)
    # @!scope class
    # @param queues [Array<string] ordered names of queues
    # @return [ActiveRecord::Relation]
    scope :queue_ordered, (lambda do |queues|
      qualified_queue_name = "#{quoted_table_name}.#{adapter_class.quote_column_name('queue_name')}"
      clauses = queues.map.with_index do |queue_name, index|
        sanitize_sql_array(["WHEN #{qualified_queue_name} = ? THEN ?", queue_name, index])
      end
      order(Arel.sql("(CASE #{clauses.join(' ')} ELSE #{queues.size} END)"))
    end)

    # Order jobs by scheduled or created (oldest first).
    # @!method schedule_ordered
    # @!scope class
    # @return [ActiveRecord::Relation]
    scope :schedule_ordered, -> { order(scheduled_at: :asc) }

    # Get Jobs on queues that match the given queue string.
    # @!method queue_string(string)
    # @!scope class
    # @param string [String]
    #   A string expression describing what queues to select. See
    #   {Job.queue_parser} or
    #   {file:README.md#optimize-queues-threads-and-processes} for more details
    #   on the format of the string. Note this only handles individual
    #   semicolon-separated segments of that string format.
    # @return [ActiveRecord::Relation]
    scope :queue_string, (lambda do |string|
      parsed = queue_parser(string)

      if parsed[:all]
        all
      elsif parsed[:exclude]
        where.not(queue_name: parsed[:exclude]).or where(queue_name: nil)
      elsif parsed[:include]
        where(queue_name: parsed[:include])
      end
    end)

    scope :labeled, (lambda do |labels|
      where(Arel::Nodes::InfixOperation.new('&&', arel_table[:labels], Arel.sql(sanitize_sql_array(["ARRAY[?]::text[]", Array(labels)])))) if labels.present?
    end)

    class << self
      # Parse a string representing a group of queues into a more readable data
      # structure.
      # @param string Queue string
      # @return
      #   How to match a given queue. It can have the following keys and values:
      #   - +{ all: true }+ indicates that all queues match.
      #   - +{ exclude: Array<String> }+ indicates the listed queue names should
      #     not match.
      #   - +{ include: Array<String> }+ indicates the listed queue names should
      #     match.
      #   - +{ include: Array<String>, ordered_queues: true }+ indicates the listed
      #     queue names should match, and dequeue should respect queue order.
      # @example
      #   GoodJob::Execution.queue_parser('-queue1,queue2')
      #   => { exclude: [ 'queue1', 'queue2' ] }
      #: (String string) -> Hash[Symbol, untyped]
      def queue_parser(string)
        string = string.strip.presence || '*'

        case string.first
        when '-'
          exclude_queues = true
          string = string.delete_prefix('-')
        when '+'
          ordered_queues = true
          string = string.delete_prefix('+')
        end

        queues = string.split(',').map(&:strip)

        if queues.include?('*')
          { all: true }
        elsif exclude_queues
          { exclude: queues }
        elsif ordered_queues
          {
            include: queues,
            ordered_queues: true,
          }
        else
          { include: queues }
        end
      end

      # Arel node that extracts a JSON attribute as text.
      # @param json The JSON column or expression.
      # @param attr Name of the attribute to extract.
      #: (Arel::Attributes::Attribute json, String attr) -> Arel::Nodes::Grouping
      def json_string(json, attr)
        Arel::Nodes::Grouping.new(Arel::Nodes::InfixOperation.new('->>', json, Arel::Nodes.build_quoted(attr)))
      end

      # Arel attribute for the +job_class+ column.
      #: -> Arel::Attributes::Attribute
      def params_job_class
        arel_table[:job_class]
      end

      # Arel node for the execution count in +serialized_params+, cast to an integer.
      #: -> Arel::Nodes::InfixOperation
      def params_execution_count
        Arel::Nodes::InfixOperation.new(
          '::',
          json_string(arel_table['serialized_params'], 'executions'),
          Arel.sql('integer')
        )
      end

      # Whether the migration that adds the unfinished jobs index has run.
      # Warns about pending migrations if it has not.
      #: -> bool
      def historic_finished_at_index_migrated?
        index_exists = connection_pool.with_connection do |connection|
          connection.index_name_exists?(table_name, "index_good_jobs_on_queue_name_priority_scheduled_at_unfinished")
        end
        return true if index_exists

        migration_pending_warning!
        false
      end

      # Releases jobs locked by a process that is no longer running.
      # @param locked_by_id the process ID
      #: (String locked_by_id) -> void
      def release_process(locked_by_id)
        where(locked_by_id: locked_by_id).update_all(locked_by_id: nil, locked_at: nil) # rubocop:disable Rails/SkipsModelValidations
      end

      # Whether the migration that adds the lock type index has run.
      # Warns about pending migrations if it has not.
      #: -> bool
      def lock_type_migrated?
        index_exists = connection_pool.with_connection do |connection|
          connection.index_name_exists?(table_name, :index_good_jobs_for_candidate_dequeue_unlocked)
        end
        return true if index_exists

        migration_pending_warning!
        false
      end

      # Returns true if the lock_type column exists on the good_jobs table.
      # Used to guard lock_type writes for zero-downtime deployment safety:
      # if the migration hasn't run yet, all strategies fall back to :advisory.
      #: -> bool
      def lock_type_column_exists?
        return @_lock_type_column_exists if defined?(@_lock_type_column_exists)

        @_lock_type_column_exists = connection_pool.with_connection { |conn| conn.column_exists?(table_name, :lock_type) }
      end

      # Clear cached column information, including whether the +lock_type+ column exists.
      #: -> void
      def reset_column_information
        remove_instance_variable(:@_lock_type_column_exists) if instance_variable_defined?(:@_lock_type_column_exists)
        super
      end

      # Returns the effective lock strategy, falling back to :advisory if the
      # lock_type column hasn't been migrated yet.
      # @param strategy The configured lock strategy.
      #: (?Symbol strategy) -> Symbol
      def effective_lock_strategy(strategy = GoodJob.configuration.lock_strategy)
        return :advisory unless lock_type_column_exists?

        strategy
      end
    end

    # Build a new, unsaved job from an Active Job instance.
    # @param active_job The job to build from.
    # @param scheduled_at When the job should run. Defaults to the Active Job's +scheduled_at+.
    #: (ActiveJob::Base active_job, ?scheduled_at: (Time | ActiveSupport::TimeWithZone)?) -> GoodJob::Job
    def self.build_for_enqueue(active_job, scheduled_at: nil)
      new(**enqueue_args(active_job, scheduled_at: scheduled_at))
    end

    # Construct arguments for GoodJob::Job from an ActiveJob instance.
    # @param active_job The job to build arguments from.
    # @param scheduled_at When the job should run. Defaults to the Active Job's +scheduled_at+.
    #: (ActiveJob::Base active_job, ?scheduled_at: (Time | ActiveSupport::TimeWithZone)?) -> Hash[Symbol, untyped]
    def self.enqueue_args(active_job, scheduled_at: nil)
      reenqueued_current_job = CurrentThread.active_job_id && CurrentThread.active_job_id == active_job.job_id
      current_job = CurrentThread.job

      execution_args = {
        id: active_job.job_id,
        active_job_id: active_job.job_id,
        job_class: active_job.class.name,
        queue_name: active_job.queue_name.presence || DEFAULT_QUEUE_NAME,
        priority: active_job.priority || DEFAULT_PRIORITY,
        serialized_params: active_job.serialize,
      }

      now = Time.current
      execution_args[:created_at] = now if !reenqueued_current_job || GoodJob.configuration.dequeue_query_sort == :created_at
      execution_args[:scheduled_at] = if scheduled_at
                                        scheduled_at
                                      elsif active_job.scheduled_at
                                        Time.zone.at(active_job.scheduled_at)
                                      else
                                        now
                                      end

      execution_args[:concurrency_key] = active_job.try(:good_job_concurrency_key) if active_job.respond_to?(:good_job_concurrency_key)

      job_labels = active_job.try(:good_job_labels)
      if job_labels&.any?
        labels = job_labels.dup
        labels.map! { |label| label.to_s.strip.presence }
        labels.tap(&:compact!).tap(&:uniq!)
        execution_args[:labels] = labels
      end

      if reenqueued_current_job
        execution_args[:batch_id] = current_job.batch_id
        execution_args[:batch_callback_id] = current_job.batch_callback_id
        execution_args[:cron_key] = current_job.cron_key
      else
        execution_args[:batch_id] = GoodJob::Batch.current_batch_id
        execution_args[:batch_callback_id] = GoodJob::Batch.current_batch_callback_id
        execution_args[:cron_key] = CurrentThread.cron_key
        execution_args[:cron_at] = CurrentThread.cron_at
      end

      execution_args
    end

    # Finds the next eligible Execution, acquire an advisory lock related to it, and
    # executes the job.
    # @param lock_id Process UUID used as the lock identifier
    # @param parsed_queues Optional parsed queue config
    # @param queue_select_limit Optional candidate selection limit
    # @yield The next eligible job, or +nil+ if none found, before it is performed.
    # @return
    #   If a job was executed, returns an array with the {Execution} record, the
    #   return value for the job's +#perform+ method, and the exception the job
    #   raised, if any (if the job raised, then the second array entry will be
    #   +nil+). If there were no jobs to execute, returns +nil+.
    #: (lock_id: String?, ?parsed_queues: Hash[Symbol, untyped]?, ?queue_select_limit: Integer?) ?{ (GoodJob::Job?) -> void } -> GoodJob::ExecutionResult?
    def self.perform_with_advisory_lock(lock_id:, parsed_queues: nil, queue_select_limit: nil, &block)
      unfinished.dequeueing_ordered(parsed_queues)
                .only_scheduled
                .exclude_paused
                .limit(1)
                .with_advisory_lock_claim(select_limit: queue_select_limit) do |job|
        if job&.executable?
          yield(job) if block_given?
          job.perform(lock_id: lock_id)
        else
          yield(nil) if block_given?
          nil
        end
      end
    end

    # Dispatches to the appropriate perform method based on lock_strategy.
    # @param lock_id Process UUID used as the lock identifier
    # @param parsed_queues Optional parsed queue config
    # @param queue_select_limit Optional candidate selection limit
    # @param lock_strategy One of :advisory, :skiplocked, :hybrid
    # @yield The claimed job, or nil if none found
    # @return The result of the job, or +nil+ if no job was found.
    #: (lock_id: String?, ?parsed_queues: Hash[Symbol, untyped]?, ?queue_select_limit: Integer?, ?lock_strategy: Symbol) ?{ (GoodJob::Job?) -> void } -> GoodJob::ExecutionResult?
    def self.perform_with_lock(lock_id:, parsed_queues: nil, queue_select_limit: nil, lock_strategy: :advisory, &block)
      lock_strategy = effective_lock_strategy(lock_strategy)
      case lock_strategy
      when :advisory   then perform_with_advisory_lock(lock_id: lock_id, parsed_queues: parsed_queues, queue_select_limit: queue_select_limit, &block)
      when :skiplocked then perform_with_skip_locked(lock_id: lock_id, parsed_queues: parsed_queues, &block)
      when :hybrid     then perform_with_hybrid_lock(lock_id: lock_id, parsed_queues: parsed_queues, &block)
      end
    end

    # Claims and performs a job using SELECT FOR UPDATE SKIP LOCKED.
    # No session-level advisory locks are acquired.
    # @param lock_id Process UUID used as the lock identifier
    # @param parsed_queues Optional parsed queue config
    # @yield [Job, nil] The claimed job, or nil if none found
    # @return The result of performing the job, or +nil+ if no job was found.
    #: (lock_id: String?, ?parsed_queues: Hash[Symbol, untyped]?) ?{ (GoodJob::Job?) -> void } -> GoodJob::ExecutionResult?
    def self.perform_with_skip_locked(lock_id:, parsed_queues: nil, &block)
      unfinished.where(locked_by_id: nil)
                .dequeueing_ordered(parsed_queues)
                .only_scheduled
                .exclude_paused
                .limit(1)
                .with_skip_locked_claim(locked_by_id: lock_id, locked_at: Time.current, lock_type: :skiplocked) do |job|
        if job
          yield(job) if block_given?
          job.perform(lock_id: lock_id, already_claimed: true)
        else
          yield(nil) if block_given?
          nil
        end
      end
    end

    # Claims and performs a job using SELECT FOR UPDATE SKIP LOCKED combined with
    # a session-level advisory lock for pg_locks visibility.
    # @param lock_id Process UUID used as the lock identifier
    # @param parsed_queues Optional parsed queue config
    # @yield [Job, nil] The claimed job, or nil if none found
    # @return The result of performing the job, or +nil+ if no job was found.
    #: (lock_id: String?, ?parsed_queues: Hash[Symbol, untyped]?) ?{ (GoodJob::Job?) -> void } -> GoodJob::ExecutionResult?
    def self.perform_with_hybrid_lock(lock_id:, parsed_queues: nil, &block)
      unfinished.where(locked_by_id: nil)
                .dequeueing_ordered(parsed_queues)
                .only_scheduled
                .exclude_paused
                .limit(1)
                .with_hybrid_lock_claim(locked_by_id: lock_id, locked_at: Time.current, lock_type: :hybrid) do |job|
        if job
          yield(job) if block_given?
          job.perform(lock_id: lock_id, already_claimed: true)
        else
          yield(nil) if block_given?
          nil
        end
      end
    end

    # Fetches the scheduled execution time of the next eligible Execution(s).
    # @param after Find jobs scheduled after this time. Defaults to now.
    # @param limit Number of future timestamps to return.
    # @param now_limit Number of past timestamps to return.
    #: (?after: (DateTime | Time | ActiveSupport::TimeWithZone)?, ?limit: Integer?, ?now_limit: Integer?) -> Array[Time | ActiveSupport::TimeWithZone]
    def self.next_scheduled_at(after: nil, limit: 100, now_limit: nil)
      query = unfinished.where(locked_by_id: nil).schedule_ordered

      after ||= Time.current
      after_bind = bind_value('scheduled_at', after, ActiveRecord::Type::DateTime)
      after_query = query.where(arel_table['scheduled_at'].gt(after_bind))
      after_at = after_query.limit(limit).pluck(:scheduled_at)

      if now_limit&.positive?
        now_bind = bind_value('scheduled_at', Time.current, ActiveRecord::Type::DateTime)
        now_query = query.where(arel_table['scheduled_at'].lt(now_bind))
        now_at = now_query.limit(now_limit).pluck(:scheduled_at)
      end

      Array(now_at) + after_at
    end

    # Places an ActiveJob job on a queue by creating a new {Execution} record.
    # @param active_job
    #   The job to enqueue.
    # @param scheduled_at
    #   When the job should run. If blank, the Active Job instance's +scheduled_at+ is used.
    # @param create_with_advisory_lock
    #   Whether to establish a lock on the {Execution} record after it is created.
    # @param lock_id
    #   When provided, sets locked_by_id/locked_at/lock_type on the job at creation (for inline non-advisory claiming).
    # @param lock_type
    #   The lock type to record when +lock_id+ is given (e.g. +:skiplocked+, +:hybrid+).
    # @return
    #   The new job record for the queued ActiveJob job, or +false+ if a cron job with the same key was already enqueued.
    #: (ActiveJob::Base active_job, ?scheduled_at: (Time | ActiveSupport::TimeWithZone)?, ?create_with_advisory_lock: bool,
    #|  ?lock_id: String?, ?lock_type: Symbol?) -> (GoodJob::Job | false)
    def self.enqueue(active_job, scheduled_at: nil, create_with_advisory_lock: false, lock_id: nil, lock_type: nil)
      ActiveSupport::Notifications.instrument("enqueue_job.good_job", { active_job: active_job, scheduled_at: scheduled_at, create_with_advisory_lock: create_with_advisory_lock }) do |instrument_payload|
        current_job = CurrentThread.job

        retried = current_job && current_job.active_job_id == active_job.job_id
        if retried
          job = current_job
          job.assign_attributes(enqueue_args(active_job, scheduled_at: scheduled_at))
          job.scheduled_at ||= Time.current
          # TODO: these values ideally shouldn't be persisted until the current_job is finished
          #   which will require handling `retry_job` being called from outside the job context.
          job.performed_at = nil
          job.finished_at = nil
        else
          job = build_for_enqueue(active_job, scheduled_at: scheduled_at)
        end

        if create_with_advisory_lock
          if job.persisted?
            job.advisory_lock
          else
            job.create_with_advisory_lock = true
          end
        end

        job.assign_attributes(locked_by_id: lock_id, locked_at: Time.current, lock_type: lock_type) if lock_id

        instrument_payload[:job] = job
        begin
          job.save!
        rescue ActiveRecord::RecordNotUnique
          raise unless job.cron_key

          # Active Job doesn't have a clean way to cancel an enqueue for unexceptional reasons
          # This is a workaround to mark it as having been halted in before_enqueue
          active_job.send(:halted_callback_hook, "duplicate_cron_key", "good_job")
          return false
        end

        CurrentThread.retried_job = job if retried

        active_job.provider_job_id = job.id
        raise "These should be equal" if active_job.provider_job_id != active_job.job_id

        job
      end
    end

    # Format an error as a string for the +error+ column.
    # @param error The error to format.
    # @raise [ArgumentError] if +error+ is not an Exception.
    #: (untyped error) -> String
    def self.format_error(error)
      raise ArgumentError unless error.is_a?(Exception)

      [error.class.to_s, ERROR_MESSAGE_SEPARATOR, clean_string(error.message)].join
    end

    # Removes null bytes and invalid characters, which Postgres cannot store.
    # @param string The value to clean. It is converted to a String.
    # @return The cleaned string, encoded as UTF-8.
    #: (untyped string) -> String
    def self.clean_string(string)
      string.to_s.encode(Encoding::UTF_8, invalid: :replace, undef: :replace, replace: "").scrub("").delete("\u0000")
    end

    # Supports jobs that use +enqueue_after_transaction_commit+.
    # If any of the classes enqueue after commit, the block runs after all transactions commit.
    # Otherwise the block runs now.
    # @param good_job_or_active_job_classes Jobs, job class names, or Active Job classes to check.
    # @yield Whether the block was deferred until after commit.
    #: (untyped good_job_or_active_job_classes) { (bool) -> void } -> void
    def self.defer_after_commit_maybe(good_job_or_active_job_classes, &block)
      if enqueue_after_commit?(good_job_or_active_job_classes)
        ActiveRecord.after_all_transactions_commit { yield(true) }
      else
        yield(false)
      end
    end

    # Whether Active Job would defer enqueuing any of these job classes until the transaction commits.
    # @param good_job_or_active_job_classes Jobs, job class names, or Active Job classes to check.
    #: (untyped good_job_or_active_job_classes) -> bool
    def self.enqueue_after_commit?(good_job_or_active_job_classes)
      return false unless ActiveRecord.respond_to?(:after_all_transactions_commit)

      Array(good_job_or_active_job_classes).any? do |klass|
        active_job_class = case klass
                           when String
                             klass.constantize
                           when Job
                             klass.job_class&.constantize
                           else
                             klass
                           end

        active_job_class_enqueues_after_commit?(active_job_class)
      end
    end

    # Rails 7.2 lets the queue adapter decide when a job's enqueue_after_transaction_commit is :default.
    # Rails 8.0 removed AbstractAdapter#enqueue_after_transaction_commit? and treats :default as false.
    ADAPTER_DECIDES_ENQUEUE_AFTER_COMMIT = defined?(ActiveJob::QueueAdapters::AbstractAdapter) &&
                                           ActiveJob::QueueAdapters::AbstractAdapter.method_defined?(:enqueue_after_transaction_commit?)
    private_constant :ADAPTER_DECIDES_ENQUEUE_AFTER_COMMIT

    # Rails 8.1 dropped the deprecated :always/:never/:default symbols and checks truthiness.
    SYMBOLS_ARE_TRUTHY = defined?(ActiveJob::EnqueueAfterTransactionCommit::ActiveJobMethods).present?
    private_constant :SYMBOLS_ARE_TRUTHY

    # Mirrors ActiveJob::EnqueueAfterTransactionCommit#raw_enqueue.
    # @param active_job_class The job class to check.
    # @return Whether Active Job defers the job's enqueue until after the transaction commits.
    #: (untyped active_job_class) -> bool
    def self.active_job_class_enqueues_after_commit?(active_job_class)
      return false unless active_job_class.respond_to?(:enqueue_after_transaction_commit)

      value = active_job_class.enqueue_after_transaction_commit
      if ADAPTER_DECIDES_ENQUEUE_AFTER_COMMIT # Rails 7.2: only :always and :never are fixed
        return true if value == :always
        return false if value == :never

        adapter = active_job_class.queue_adapter
        return adapter.respond_to?(:enqueue_after_transaction_commit?) && adapter.enqueue_after_transaction_commit?
      end
      return value ? true : false if SYMBOLS_ARE_TRUTHY # Rails 8.1+: any truthy value defers

      case value # Rails 8.0
      when :always then true
      when :never, :default then false
      else value ? true : false
      end
    end
    private_class_method :active_job_class_enqueues_after_commit?

    # TODO: it would be nice to enforce these values at the model
    # validates :active_job_id, presence: true
    # validates :scheduled_at, presence: true
    # validates :job_class, presence: true
    # validates :error_event, presence: true, if: -> { error.present? }

    # The most recent error message.
    # If the job has been retried, the error will be fetched from the previous {Execution} record.
    #: -> String?
    def recent_error
      GoodJob.deprecator.warn(<<~DEPRECATION)
        The `GoodJob::Job#recent_error` method is deprecated and will be removed in the next major release.

        Replace usage of GoodJob::Job#recent_error with `GoodJob::Job#error`.
      DEPRECATION
      error
    end

    # Errors for the job to be displayed in the Dashboard.
    #: -> String?
    def display_error
      return error if error.present?

      serialized_params.fetch('exception_executions', {}).map do |exception, count|
        "#{exception}: #{count}"
      end.join(', ')
    end

    # Return formatted serialized_params for display in the dashboard
    #: -> Hash[untyped, untyped]
    def display_serialized_params
      serialized_params.merge({
                                "arguments" => display_arguments,
                                _good_job: attributes.except('serialized_params', 'locktype', 'owns_advisory_lock'),
                              })
    end

    # Used when displaying this job in the GoodJob dashboard.
    #: -> String?
    def display_name
      job_class
    end

    # Number of times the job has been executed.
    #: -> Integer
    def executions_count
      super || 0
    end

    # Tests whether the job is being executed right now.
    #: -> bool
    def running?
      # Avoid N+1 Query: `.includes_advisory_locks`
      if has_attribute?(:locktype)
        self['locktype'].present? || locked_by_id.present?
      else
        advisory_locked? || locked_by_id.present?
      end
    end

    # Tests whether the job has finished (succeeded or discarded).
    #: -> bool
    def finished?
      finished_at.present?
    end

    # Tests whether the job has finished but with an error.
    #: -> bool
    def discarded?
      finished? && error.present?
    end

    # Tests whether the job has finished without error
    #: -> bool
    def succeeded?
      finished? && !discarded?
    end

    # Retry a job that has errored and been discarded.
    # This action will create a new {Execution} record for the job.
    # @return The new Active Job instance for the retry.
    #: -> (ActiveJob::Base | false)?
    def retry_job
      Rails.application.executor.wrap do
        with_batch_lock do
          retried_job = _retry_job
          batch&._reopen_after_retry unless finished?
          retried_job
        end
      end
    end

    # The caller must hold the batch's lock, and reopen the batch.
    #: -> (ActiveJob::Base | false)?
    def _retry_job
      with_appropriate_lock do |reloaded|
        reload unless reloaded
        active_job = self.active_job(ignore_deserialization_errors: true)

        raise ActiveJobDeserializationError if active_job.nil?
        raise AdapterNotGoodJobError unless active_job.class.queue_adapter.is_a? GoodJob::Adapter
        raise ActionForStateMismatchError if finished_at.blank? || error.blank?

        # Update the executions count because the previous execution will not have been preserved
        # Do not update `exception_executions` because that comes from rescue_from's arguments
        active_job.executions = (active_job.executions || 0) + 1

        begin
          error_class, error_message = error.to_s.split(ERROR_MESSAGE_SEPARATOR).map(&:strip)
          error = error_class ? error_class.constantize.new(error_message) : StandardError.new(error)
        rescue StandardError
          error = StandardError.new(error)
        end

        # Populated by a block that may be deferred until after the transaction commits
        new_active_jobs = []

        # Run an inline retry after the transaction commits, so the job doesn't run inside GoodJob's transaction
        buffer = GoodJob::Adapter::InlineBuffer.capture do
          transaction do
            self.error_event = :retried if error
            save!

            # A batch must not be unlocked before its job is retried, so don't defer those
            Job.defer_after_commit_maybe(batch_id ? [] : active_job.class) do
              GoodJob::CurrentThread.within do |current_thread|
                current_thread.job = self
                current_thread.retry_now = true

                # NOTE: I18n.with_locale necessary until fixed in rails https://github.com/rails/rails/pull/52121
                I18n.with_locale(active_job.locale) do
                  new_active_jobs << if batch_id && Job.enqueue_after_commit?(active_job.class)
                                       # What ActiveJob::Base#retry_job does
                                       active_job.send(:instrument, :enqueue_retry, error: error, wait: 0) do
                                         GoodJob::Adapter._immediate_enqueue(active_job, wait: 0, error: error)
                                       end
                                     else
                                       active_job.retry_job(wait: 0, error: error)
                                     end
                end
              end
            end
          end
        end
        buffer.call

        new_active_jobs.first
      end
    end

    # Discard a job so that it will not be executed further.
    # This action will add a {DiscardJobError} to the job's {Execution} and mark it as finished.
    # @param message Error message to record on the job.
    #: (String message) -> void
    def discard_job(message)
      Rails.application.executor.wrap do
        if self.class.effective_lock_strategy == :skiplocked
          with_batch_lock do
            transaction do
              # Lock executions before the job so that they can't deadlock
              executions.where(finished_at: nil).lock("FOR NO KEY UPDATE").load
              with_appropriate_lock { _discard_job(message) }
            end
          end
        else
          # Hold the job's lock until the discard commits, so that no worker starts the job
          with_appropriate_lock { with_batch_lock { _discard_job(message) } }
        end
      end
    end

    # Force discard a job so that it will not be executed further. Force discard allows discarding
    # a running job.
    # This action will add a {DiscardJobError} to the job's {Execution} and mark it as finished.
    # @param message Error message to record on the job.
    #: (String message) -> void
    def force_discard_job(message)
      Rails.application.executor.wrap do
        with_batch_lock { _discard_job(message) }
      end
    end

    # Reschedule a scheduled job so that it executes immediately (or later) by the next available execution thread.
    # @param scheduled_at When to reschedule the job
    #: (?(DateTime | Time | ActiveSupport::TimeWithZone) scheduled_at) -> void
    def reschedule_job(scheduled_at = Time.current)
      with_appropriate_lock do |reloaded|
        reload unless reloaded
        raise ActionForStateMismatchError if finished_at.present?

        update(scheduled_at: scheduled_at)
      end
    end

    # Destroy all of a discarded or finished job's executions from the database so that it will no longer appear on the dashboard.
    #: -> void
    def destroy_job
      with_appropriate_lock do
        raise ActionForStateMismatchError if finished_at.blank?

        destroy
      end
    end

    # Merge keys into the serialized params of a job that is being performed,
    # leaving its other serialized params as they are in the database. The job
    # is only updated while this execution is still performing it: not after
    # it has finished (e.g. it was discarded) or been picked up by another
    # execution, so a stale execution can't overwrite a newer one's data.
    # @param params [Hash] top-level keys to set in the serialized params
    # @return [Boolean] whether the job was updated
    def update_serialized_params(params)
      updated = self.class.where(id: id, finished_at: nil, executions_count: executions_count)
                    .update_all(["serialized_params = serialized_params || ?::jsonb", params.to_json]) # rubocop:disable Rails/SkipsModelValidations
      return false if updated.zero?

      self.serialized_params = serialized_params.merge(params.as_json)
      clear_attribute_changes([:serialized_params])
      true
    end

    # Build an ActiveJob instance and deserialize the arguments, using `#active_job_data`.
    #
    # @param ignore_deserialization_errors
    #   Whether to ignore ActiveJob::DeserializationError and NameError when deserializing the arguments.
    #   This is most useful if you aren't planning to use the arguments directly.
    # @return The Active Job instance, or +nil+ if deserialization failed and errors are ignored.
    #: (?ignore_deserialization_errors: bool) -> ActiveJob::Base?
    def active_job(ignore_deserialization_errors: false)
      ActiveJob::Base.deserialize(active_job_data).tap do |aj|
        aj.send(:deserialize_arguments_if_needed)
      rescue ActiveJob::DeserializationError
        raise unless ignore_deserialization_errors
      end
    rescue NameError
      raise unless ignore_deserialization_errors
    end

    # Execute the ActiveJob job this {Execution} represents.
    # @param lock_id Process UUID used as the lock identifier
    # @param already_claimed When true, skips writing the lock columns because the CTE claim already set them.
    # @return
    #   The return value of the job's +#perform+ method and the
    #   exception raised by the job, if any. If the job completed successfully,
    #   the exception will be +nil+ and vice versa.
    #: (lock_id: String?, ?already_claimed: bool) -> GoodJob::ExecutionResult
    def perform(lock_id:, already_claimed: false)
      run_callbacks(:perform) do
        raise PreviouslyPerformedError, 'Cannot perform a job that has already been performed' if finished_at

        job_performed_at = Time.current
        monotonic_start = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC)
        execution, result, preserve = GoodJob::CurrentThread.within do |current_thread|
          current_thread.reset
          current_thread.job = self

          existing_performed_at = performed_at
          if existing_performed_at
            current_thread.execution_interrupted = existing_performed_at

            interrupt_error_string = self.class.format_error(GoodJob::InterruptedError.new("Interrupted after starting perform at '#{existing_performed_at}'"))
            self.error = interrupt_error_string
            self.error_event = ErrorEvents::INTERRUPTED
            monotonic_duration = (::Process.clock_gettime(::Process::CLOCK_MONOTONIC) - monotonic_start).seconds

            interrupted_execution_attrs = {
              error: interrupt_error_string,
              finished_at: job_performed_at,
              error_event: error_event,
              duration: monotonic_duration,
            }
            executions.where(finished_at: nil).where.not(performed_at: nil).update_all(interrupted_execution_attrs) # rubocop:disable Rails/SkipsModelValidations
          end

          execution = transaction do
            execution_attrs = {
              job_class: job_class,
              queue_name: queue_name,
              serialized_params: serialized_params,
              scheduled_at: scheduled_at || created_at,
              created_at: job_performed_at,
              process_id: lock_id,
            }
            job_attrs = {
              performed_at: job_performed_at,
              executions_count: executions_count + 1,
            }
            unless already_claimed
              job_attrs[:locked_by_id] = lock_id
              job_attrs[:locked_at] = Time.current
              job_attrs[:lock_type] = :advisory if self.class.lock_type_column_exists?
            end

            created_execution = executions.create!(execution_attrs)
            update!(job_attrs)
            created_execution
          end

          result = ActiveSupport::Notifications.instrument("perform_job.good_job", { job: self, execution: execution, process_id: current_thread.process_id, thread_name: current_thread.thread_name }) do |instrument_payload|
            value = ActiveJob::Base.execute(active_job_data)
            active_job = current_thread.active_job

            if value.is_a?(Exception)
              handled_error = value
              value = nil
            end
            handled_error ||= current_thread.error_on_retry || current_thread.error_on_discard
            error_event = if !handled_error
                            nil
                          elsif handled_error == current_thread.error_on_discard
                            ErrorEvents::DISCARDED
                          elsif handled_error == current_thread.error_on_retry
                            ErrorEvents::RETRIED
                          elsif handled_error == current_thread.error_on_retry_stopped
                            ErrorEvents::RETRY_STOPPED
                          elsif handled_error
                            ErrorEvents::HANDLED
                          end

            instrument_payload.merge!(
              value: value,
              error: handled_error,
              handled_error: handled_error,
              retried: current_thread.retried_job.present?,
              error_event: error_event
            )
            ExecutionResult.new(value: value, active_job: active_job, handled_error: handled_error, error_event: error_event, retried_job: current_thread.retried_job)
          rescue *GoodJob.handled_exception_classes => e
            active_job ||= current_thread.active_job
            error_event = if e.is_a?(GoodJob::InterruptError)
                            ErrorEvents::INTERRUPTED
                          elsif e == current_thread.error_on_retry_stopped
                            ErrorEvents::RETRY_STOPPED
                          else
                            ErrorEvents::UNHANDLED
                          end

            instrument_payload.merge!(
              error: e,
              unhandled_error: e,
              error_event: error_event
            )
            ExecutionResult.new(value: nil, active_job: active_job, unhandled_error: e, error_event: error_event)
          end

          job_attributes = { locked_by_id: nil, locked_at: nil }
          job_attributes[:lock_type] = nil if self.class.lock_type_column_exists?

          job_error = result.handled_error || result.unhandled_error
          if job_error
            error_string = self.class.format_error(job_error)

            job_attributes[:error] = error_string
            job_attributes[:error_event] = result.error_event

            execution.error = error_string
            execution.error_event = result.error_event
            execution.error_backtrace = job_error.backtrace
          else
            job_attributes[:error] = nil
            job_attributes[:error_event] = nil
          end

          job_finished_at = Time.current
          monotonic_duration = (::Process.clock_gettime(::Process::CLOCK_MONOTONIC) - monotonic_start).seconds
          job_attributes[:finished_at] = job_finished_at

          execution.finished_at = job_finished_at
          execution.duration = monotonic_duration

          retry_unhandled_error = result.unhandled_error && GoodJob.retry_on_unhandled_error
          reenqueued = result.retried? || retry_unhandled_error
          if reenqueued
            job_attributes[:performed_at] = nil
            job_attributes[:finished_at] = nil
          end

          # Decide retention while this job is still the current job, so that
          # `job.batch` resolves in a `preserve_job_records` callback.
          # Decide before assigning the completion attributes, so that a callback
          # that adds the job to a batch cannot persist its completion early.
          preserve = reenqueued || cron_key.present? || preserve_job_record?(result)
          assign_attributes(job_attributes)

          [execution, result, preserve]
        end

        save_result = proc do
          if preserve
            transaction do
              execution.save!
              save!
            end
          else
            destroy!
          end
        end

        if batch_id && discarded?
          # Save the job and mark the batch together, so that no other job can finish the batch in between
          with_batch_lock do
            save_result.call
            mark_batch_discarded
          end
        else
          save_result.call
        end

        release_concurrency_claims

        result
      end
    end

    # Tests whether this job is safe to be executed by this thread.
    #: -> bool
    def executable?
      reload.finished_at.blank?
    rescue ActiveRecord::RecordNotFound
      false
    end

    # The execution number of the next run of this job.
    #: -> Integer
    def number
      serialized_params.fetch('executions', 0) + 1
    end

    # Time between when this job was expected to run and when it started running.
    # @return Seconds, or +nil+ if the job is not yet due.
    #: -> Float?
    def queue_latency
      now = Time.zone.now
      expected_start = scheduled_at || created_at
      actual_start = performed_at || finished_at || now

      actual_start - expected_start unless expected_start >= now
    end

    # Time between when this job started and finished.
    # @return Seconds, or +nil+ if the job has not started.
    #: -> Float?
    def runtime_latency
      (finished_at || Time.zone.now) - performed_at if performed_at
    end

    # State that schedulers check before running this job.
    #: -> Hash[Symbol, untyped]
    def job_state
      state = { queue_name: queue_name }
      state[:scheduled_at] = scheduled_at if scheduled_at
      state
    end

    private

    # Releases concurrency claims after the job's execution has been committed,
    # promoting waiting jobs. Failures are reported but do not affect the finished job;
    # leftover claims are removed by process and job cleanup.
    #: -> void
    def release_concurrency_claims
      return unless GoodJob::ConcurrencyClaim.table_exists?
      return unless job_class&.safe_constantize.respond_to?(:good_job_concurrency_rules)

      GoodJob::ConcurrencyClaim.job_finished(self)
    rescue StandardError => e
      GoodJob._on_thread_error(e)
    end

    # Lock the job using the configured lock strategy while the block runs.
    # @yield Whether the job was reloaded while taking the lock.
    # @return The block's return value.
    #: [R] { (bool) -> R } -> R
    def with_appropriate_lock(&block)
      if self.class.effective_lock_strategy == :skiplocked
        transaction do
          reload(lock: "FOR NO KEY UPDATE")
          yield true
        end
      else
        advisory_lock { yield false }
      end
    end

    # Lock a batch before the rows of its jobs, as Batch#retry does, so that they can't deadlock.
    #: [R] { () -> R } -> R
    def with_batch_lock(&block)
      return yield unless batch_id

      result = nil #: untyped
      buffer = GoodJob::Adapter::InlineBuffer.capture do
        transaction do
          BatchRecord.new(id: batch_id).with_advisory_lock(function: "pg_advisory_xact_lock") { result = yield }
        end
      end
      buffer.call
      result
    end

    # Mark the job as discarded with a {DiscardJobError}.
    # @param message Error message to record on the job.
    # @raise [ActionForStateMismatchError] if the job has already finished.
    #: (String message) -> void
    def _discard_job(message)
      active_job = self.active_job(ignore_deserialization_errors: true)

      raise ActionForStateMismatchError if finished_at.present?
      # The job may have finished, or moved, before its batch was locked
      raise ActionForStateMismatchError if batch_id && !self.class.unfinished.exists?(id: id, batch_id: batch_id)

      job_error = GoodJob::Job::DiscardJobError.new(message)

      update_record = proc do
        now = Time.current
        error = self.class.format_error(job_error)

        transaction do
          # Update executions before the job, as Job#perform does, so that they can't deadlock
          executions.where(finished_at: nil).find_each do |execution|
            execution.update!(
              finished_at: now,
              error: error,
              error_event: :discarded,
              duration: (now - execution.created_at).seconds
            )
          end
          update(
            finished_at: now,
            error: error,
            error_event: :discarded
          )
          mark_batch_discarded if batch_id
          continue_discard_or_finish_batch
        end
      end

      if active_job.respond_to?(:instrument)
        active_job.send :instrument, :discard, error: job_error, &update_record
      else
        update_record.call
      end
    end

    # Run the block with no current batch.
    # @yield Code that runs without a current batch.
    #: { () -> void } -> void
    def reset_batch_values(&block)
      GoodJob::Batch.within_thread(batch_id: nil, batch_callback_id: nil, &block)
    end

    # Use the earliest finished_at, so that BatchRecord#_reopen_after_retry can tell which jobs were discarded since the last enqueue.
    #: -> void
    def mark_batch_discarded
      batch_scope = BatchRecord.where(id: batch_id)
      batch_discarded_at, batch_enqueued_at = batch_scope.pick(:discarded_at, :enqueued_at)
      # Batch#enqueue runs on_discard if the batch isn't enqueued yet
      @batch_newly_discarded = batch_discarded_at.nil? && batch_enqueued_at.present?
      return if batch_discarded_at && batch_discarded_at <= finished_at

      batch_scope.update_all(discarded_at: finished_at, updated_at: Time.current) # rubocop:disable Rails/SkipsModelValidations
    end

    # Continue the job's batch and callback batch after the job finishes.
    #: -> void
    def continue_discard_or_finish_batch
      newly_discarded = @batch_newly_discarded || false
      @batch_newly_discarded = false
      batch&._continue_discard_or_finish(discarded: newly_discarded)
      callback_batch&._continue_discard_or_finish
    end

    # Serialized Active Job data, with GoodJob values added, for deserializing the job.
    #: -> Hash[String, untyped]
    def active_job_data
      serialized_params.deep_dup
                       .tap do |job_data|
        job_data["provider_job_id"] = id
        job_data["good_job_concurrency_key"] = concurrency_key if concurrency_key
        job_data["good_job_labels"] = Array(labels) if labels.present?
      end
    end

    # Whether to keep the job record after it finishes, based on +GoodJob.preserve_job_records+.
    # @param result The result of performing the job.
    #: (GoodJob::ExecutionResult result) -> bool
    def preserve_job_record?(result)
      return true if GoodJob.preserve_job_records == true
      return true if result.unhandled_error && GoodJob.preserve_job_records == :on_unhandled_error
      return true if GoodJob.preserve_job_records.respond_to?(:call) && begin
        GoodJob.preserve_job_records.call(result.active_job, result.handled_error || result.unhandled_error, result.error_event)
      rescue StandardError => e
        GoodJob._on_thread_error(e)
        true
      end

      false
    end
  end
end

ActiveSupport.run_load_hooks(:good_job_job, GoodJob::Job)
