# typed: true
# frozen_string_literal: true

require "active_model"
require "concurrent/hash"
require "concurrent/scheduled_task"
require "fugit"

module GoodJob # :nodoc:
  #
  # A CronEntry represents a single scheduled item's properties.
  #
  class CronEntry
    include ActiveModel::Model

    # The configuration options for this cron entry.
    #: Hash[Symbol, untyped]
    attr_reader :params

    VALUE_TYPES = {
      args: Array,
      kwargs: Hash,
      set: Hash,
    }.freeze

    validate :validate_cron_key
    validate :validate_cron_schedule
    validate :validate_job_class
    validate :validate_value_types

    # All cron entries from the configuration.
    # @param configuration Configuration to read entries from. Defaults to {GoodJob.configuration}.
    #: (?configuration: GoodJob::Configuration?) -> Array[GoodJob::CronEntry]
    def self.all(configuration: nil)
      configuration ||= GoodJob.configuration
      configuration.cron_entries
    end

    # The most recent job for each cron entry, keyed by cron key.
    # @param cron_entries Cron entries to look up jobs for.
    #: (Array[GoodJob::CronEntry] cron_entries) -> Hash[String?, GoodJob::Job]
    def self.last_jobs_by_key(cron_entries)
      cron_keys = cron_entries.map { |entry| entry.key.to_s }
      return {} if cron_keys.empty?

      from_clause = GoodJob::Job.sanitize_sql_array(
        ["unnest(ARRAY[?]::text[]) AS cron_keys(cron_key)", cron_keys]
      )

      join_clause = <<~SQL.squish
        CROSS JOIN LATERAL (
          SELECT * FROM #{GoodJob::Job.quoted_table_name}
          WHERE #{GoodJob::Job.quoted_table_name}.cron_key = cron_keys.cron_key
          ORDER BY cron_at DESC NULLS LAST
          LIMIT 1
        ) AS lateral_jobs
      SQL

      GoodJob::Job
        .select("lateral_jobs.*")
        .from(from_clause)
        .joins(join_clause)
        .index_by(&:cron_key)
    end

    # Find a cron entry by its key.
    # @param key The cron key.
    # @param configuration Configuration to read entries from.
    # @return The matching cron entry.
    # @raise [ActiveRecord::RecordNotFound] if no entry has the key.
    #: ((String | Symbol) key, ?configuration: GoodJob::Configuration?) -> GoodJob::CronEntry
    def self.find(key, configuration: nil)
      cron_entry = all(configuration: configuration).find { |entry| entry.key == key.to_sym }
      raise ActiveRecord::RecordNotFound unless cron_entry

      cron_entry
    end

    # @param params Configuration options for the cron entry.
    #: (?Hash[Symbol, untyped] params) -> void
    def initialize(params = {})
      @params = params
    end

    # The unique key of the cron entry.
    #: -> (String | Symbol)
    def key
      params[:key]
    end

    alias id key
    alias to_param key

    # The job class, as a class, a class name, or a proc.
    #: -> untyped
    def job_class
      params[:class]
    end

    # Options passed to +ActiveJob.set+, as a Hash or a proc.
    #: -> untyped
    def set
      params[:set]
    end

    # Positional job arguments, as an Array or a proc.
    #: -> untyped
    def args
      params[:args]
    end

    # Keyword job arguments, as a Hash or a proc.
    #: -> untyped
    def kwargs
      params[:kwargs]
    end

    # A description of the cron entry.
    #: -> String?
    def description
      params[:description]
    end

    # The next time the cron entry will run.
    # @param previously_at The time of the previous run. Defaults to the time of the last job.
    #: (?previously_at: (Time | ActiveSupport::TimeWithZone)?) -> (Time | ActiveSupport::TimeWithZone)?
    def next_at(previously_at: nil)
      if cron_proc?
        result = Rails.application.executor.wrap { cron.call(previously_at || last_job_at) }
        if result.is_a?(String)
          parse_cron_string(result)&.next_time&.to_t
        else
          result
        end
      else
        fugit&.next_time&.to_t
      end
    end

    # The times the cron entry will run within a period.
    # @param period The time range to search.
    # @param previously_at The time of the previous run. Defaults to the time of the last job.
    #: (Range[Time | ActiveSupport::TimeWithZone] period, ?previously_at: (Time | ActiveSupport::TimeWithZone)?) -> Array[Time]
    def within(period, previously_at: nil)
      if cron_proc?
        result = Rails.application.executor.wrap { cron.call(previously_at || last_job_at) }
        if result.is_a?(String)
          parse_cron_string(result)&.within(period)&.map(&:to_t) || []
        else
          # A proc that returns a Time is called with the previous run's time, so when cron starts,
          # CronManager#create_task already enqueues every run missed since the last job.
          []
        end
      else
        fugit&.within(period)&.map(&:to_t) || []
      end
    end

    # Whether the cron entry is enabled.
    #: -> bool
    def enabled?
      GoodJob::Setting.cron_key_enabled?(key, default: enabled_by_default?)
    end

    # Enable the cron entry.
    #: -> void
    def enable
      GoodJob::Setting.cron_key_enable(key)
    end

    # Disable the cron entry.
    #: -> void
    def disable
      GoodJob::Setting.cron_key_disable(key)
    end

    # Enqueue a job for the cron entry.
    # @param cron_at The scheduled time of this run.
    # @return The enqueued job, or +false+/+nil+ if it was not enqueued.
    #: (?(Time | ActiveSupport::TimeWithZone)? cron_at) -> untyped
    def enqueue(cron_at = nil)
      GoodJob::CurrentThread.within do |current_thread|
        current_thread.cron_key = key
        current_thread.cron_at = cron_at

        I18n.with_locale(I18n.default_locale) do
          job_klass = resolve_job_class
          next job_klass unless job_klass.is_a?(Class)

          configured_job = job_klass.set(resolve_set)
          job_args = resolve_args
          job_kwargs = resolve_kwargs
          job_kwargs.present? ? configured_job.perform_later(*job_args, **job_kwargs) : configured_job.perform_later(*job_args)
        end
      end
    end

    # Properties of the cron entry for display in the Dashboard.
    #: -> Hash[Symbol, untyped]
    def display_properties
      {
        key: key,
        class: job_class,
        cron: display_schedule,
        set: display_property(set),
        description: display_property(description),
      }.tap do |properties|
        properties[:class] = display_property(job_class) if job_class.present?
        properties[:args] = display_property(args) if args.present?
        properties[:kwargs] = display_property(kwargs) if kwargs.present?
      end
    end

    # The cron schedule for display in the Dashboard.
    #: -> untyped
    def display_schedule
      fugit_cron = fugit
      fugit_cron ? fugit_cron.original : display_property(cron)
    end

    # Jobs enqueued by the cron entry.
    #: -> ActiveRecord::Relation
    def jobs
      GoodJob::Job.where(cron_key: key)
    end

    # The most recent job enqueued by the cron entry.
    #: -> GoodJob::Job?
    def last_job
      jobs.order("cron_at DESC NULLS LAST").first
    end

    # The cron time of the most recent job, in local time.
    #: -> (Time | ActiveSupport::TimeWithZone)?
    def last_job_at
      job = last_job
      return if job.blank?

      (job.cron_at || job.created_at).localtime
    end

    # Whether the cron entry is enabled when no setting exists.
    # Returns the configured value, which can be +nil+.
    #: -> bool?
    def enabled_by_default?
      value = params.fetch(:enabled_by_default, true)
      value.respond_to?(:call) ? value.call : value
    end

    private

    #: -> void
    def validate_cron_key
      errors.add(:key, "must be a Symbol") unless key.is_a?(Symbol)
    end

    #: -> void
    def validate_cron_schedule
      return if cron_proc?
      return if fugit.instance_of?(Fugit::Cron)

      errors.add(:cron, "'#{cron}' is not a valid schedule")
    end

    #: -> void
    def validate_job_class
      return if job_class.blank? || job_class.is_a?(Class) || job_class.respond_to?(:call)

      resolve_job_class
    rescue NameError
      errors.add(:class, "'#{job_class}' does not exist")
    end

    #: -> void
    def validate_value_types
      VALUE_TYPES.each do |attribute, type|
        value = public_send(attribute)
        next if value.blank? || value.respond_to?(:call) || value.is_a?(type)

        errors.add(attribute, "must be a #{type}")
      end
    end

    # The job class, or the result of enqueuing when a configured proc enqueues the job itself.
    #: -> (singleton(ActiveJob::Base) | ActiveJob::Base | bool)?
    def resolve_job_class
      value = job_class
      value = value.call if value.respond_to?(:call)
      value.is_a?(String) ? value.constantize : value
    end

    #: -> untyped
    def cron
      params[:cron]
    end

    #: -> bool
    def cron_proc?
      cron.respond_to?(:call)
    end

    #: -> Fugit::Cron?
    def fugit
      return @_fugit if defined?(@_fugit)

      @_fugit = parse_cron_string(cron)
    end

    #: (untyped string) -> Fugit::Cron?
    def parse_cron_string(string)
      schedule = Fugit.parse(string)
      schedule if schedule.instance_of?(Fugit::Cron)
    end

    #: -> Hash[Symbol, untyped]
    def resolve_set
      value = set || {}
      value.respond_to?(:call) ? value.call : value
    end

    #: -> Array[untyped]
    def resolve_args
      value = args || []
      value.respond_to?(:call) ? value.call : value
    end

    #: -> Hash[Symbol, untyped]?
    def resolve_kwargs
      value = kwargs || nil
      value.respond_to?(:call) ? value.call : value
    end

    #: (untyped value) -> untyped
    def display_property(value)
      case value
      when NilClass
        "None"
      when Callable
        "Lambda/Callable"
      else
        value
      end
    end
  end
end
