# typed: true
# frozen_string_literal: true

module GoodJob
  # Stores GoodJob settings, such as enabled cron entries and paused jobs, in the database.
  class Setting < BaseRecord
    CRON_KEYS_ENABLED = "cron_keys_enabled"
    CRON_KEYS_DISABLED = "cron_keys_disabled"
    PAUSES = "pauses"

    self.table_name = 'good_job_settings'
    self.implicit_order_column = 'created_at'

    # Whether a cron entry is enabled.
    # @param key Key of the cron entry.
    # @param default Whether the cron entry is enabled when no setting exists for it.
    #: (String | Symbol key, ?default: bool?) -> bool
    def self.cron_key_enabled?(key, default: true)
      if default
        cron_disabled = find_by(key: CRON_KEYS_DISABLED)&.value || []
        cron_disabled.exclude?(key.to_s)
      else
        cron_enabled = find_by(key: CRON_KEYS_ENABLED)&.value || []
        cron_enabled.include?(key.to_s)
      end
    end

    # Whether each of several cron entries is enabled, using one query per setting.
    # @param keys_with_defaults Pairs of cron entry key and whether it is enabled by default.
    # @return Whether each cron entry is enabled, keyed by cron entry key.
    #: (Array[[String | Symbol, bool?]] keys_with_defaults) -> Hash[String, bool]
    def self.cron_keys_enabled(keys_with_defaults)
      cron_disabled = find_by(key: CRON_KEYS_DISABLED)&.value || []
      cron_enabled = find_by(key: CRON_KEYS_ENABLED)&.value || []

      keys_with_defaults.to_h do |key, default|
        key_s = key.to_s
        [key_s, default ? cron_disabled.exclude?(key_s) : cron_enabled.include?(key_s)]
      end
    end

    # Enables a cron entry.
    # @param key Key of the cron entry.
    #: (String | Symbol key) -> void
    def self.cron_key_enable(key)
      key_string = key.to_s
      enabled_setting = find_or_initialize_by(key: CRON_KEYS_ENABLED) do |record|
        record.value = []
      end
      enabled_setting.value << key unless enabled_setting.value.include?(key_string)
      enabled_setting.save!

      disabled_setting = GoodJob::Setting.find_by(key: CRON_KEYS_DISABLED)
      return unless disabled_setting
      return unless disabled_setting.value&.include?(key_string)

      disabled_setting.value.delete(key_string)
      disabled_setting.save!
    end

    # Disables a cron entry.
    # @param key Key of the cron entry.
    #: (String | Symbol key) -> void
    def self.cron_key_disable(key)
      enabled_setting = GoodJob::Setting.find_by(key: CRON_KEYS_ENABLED)
      key_string = key.to_s
      enabled_keys = enabled_setting&.value
      if enabled_setting && enabled_keys&.include?(key_string)
        enabled_setting.value.delete(key_string)
        enabled_setting.save!
      end

      disabled_setting = find_or_initialize_by(key: CRON_KEYS_DISABLED) do |record|
        record.value = []
      end
      disabled_setting.value << key unless disabled_setting.value.include?(key_string)
      disabled_setting.save!
    end

    # Pauses jobs by queue, job class, or label. Give exactly one of them.
    # @param queue Queue name to pause.
    # @param job_class Job class name to pause.
    # @param label Label to pause.
    # @raise ArgumentError If not exactly one of queue, job_class, or label is given.
    #: (?queue: String | Symbol | nil, ?job_class: String | Symbol | nil, ?label: String | Symbol | nil) -> void
    def self.pause(queue: nil, job_class: nil, label: nil)
      raise ArgumentError, "Must provide exactly one of queue, job_class, or label" unless [queue, job_class, label].one?(&:present?)

      setting = find_or_initialize_by(key: PAUSES) do |record|
        record.value = { "queues" => [], "job_classes" => [], "labels" => [] }
      end

      if queue
        setting.value["queues"] ||= []
        setting.value["queues"] << queue.to_s unless setting.value["queues"].include?(queue.to_s)
      elsif job_class
        setting.value["job_classes"] ||= []
        setting.value["job_classes"] << job_class.to_s unless setting.value["job_classes"].include?(job_class.to_s)
      else
        setting.value["labels"] ||= []
        setting.value["labels"] << label.to_s unless setting.value["labels"].include?(label.to_s)
      end
      setting.save!
    end

    # Unpauses jobs by queue, job class, or label. Give exactly one of them.
    # @param queue Queue name to unpause.
    # @param job_class Job class name to unpause.
    # @param label Label to unpause.
    # @raise ArgumentError If not exactly one of queue, job_class, or label is given.
    #: (?queue: String | Symbol | nil, ?job_class: String | Symbol | nil, ?label: String | Symbol | nil) -> void
    def self.unpause(queue: nil, job_class: nil, label: nil)
      raise ArgumentError, "Must provide exactly one of queue, job_class, or label" unless [queue, job_class, label].one?(&:present?)

      setting = find_by(key: PAUSES)
      return unless setting

      if queue
        return unless setting.value["queues"]&.include?(queue.to_s)

        setting.value["queues"].delete(queue.to_s)
      elsif job_class
        return unless setting.value["job_classes"]&.include?(job_class.to_s)

        setting.value["job_classes"].delete(job_class.to_s)
      else
        return unless setting.value["labels"]&.include?(label.to_s)

        setting.value["labels"].delete(label.to_s)
      end
      setting.save!
    end

    # Whether jobs are paused. Give at most one of the arguments.
    # With no arguments, checks whether anything is paused.
    # @param active_job Job to check by its queue, class, and labels.
    # @param queue Queue name to check.
    # @param job_class Job class name to check.
    # @param label Label to check.
    # @return When +active_job+ is given, the reason it is paused or +false+.
    #   The reason is +:queue_name_paused+, +:job_class_paused+, or +:label_paused+.
    #   Otherwise, whether the given item is paused.
    # @raise ArgumentError If more than one argument is given.
    #: (?active_job: ActiveJob::Base?, ?queue: String?, ?job_class: String?, ?label: String?) -> (Symbol | bool)
    def self.paused?(active_job: nil, queue: nil, job_class: nil, label: nil)
      raise ArgumentError, "Must provide at most one of active_job, queue, job_class, or label" if [active_job, queue, job_class, label].many?(&:present?)

      if active_job
        pauses = paused

        return :queue_name_paused if pauses[:queues].include?(active_job.queue_name.to_s)
        return :job_class_paused if pauses[:job_classes].include?(active_job.class.to_s)

        labels = Array(active_job.try(:good_job_labels))
        labels = labels.filter_map { |label| label.to_s.presence }.uniq

        return :label_paused if (labels & pauses[:labels]).any?

        false
      elsif queue
        queue.in? paused(:queues)
      elsif job_class
        job_class.in? paused(:job_classes)
      elsif label
        label.in? paused(:labels)
      else
        paused.values.any?(&:any?)
      end
    end

    # Paused queues, job classes, and labels.
    # @param type Return only this type of paused item: +:queues+, +:job_classes+, or +:labels+.
    # @return Hash with +:queues+, +:job_classes+, and +:labels+ arrays, or one array when +type+ is given.
    #: (?Symbol? type) -> untyped
    def self.paused(type = nil)
      setting = uncached { find_by(key: PAUSES) }
      pauses = setting&.value&.deep_dup || { "queues" => [], "job_classes" => [], "labels" => [] }
      pauses = pauses.with_indifferent_access

      case type
      when :queues
        pauses["queues"]
      when :job_classes
        pauses["job_classes"]
      when :labels
        pauses["labels"]
      else
        {
          queues: pauses["queues"] || [],
          job_classes: pauses["job_classes"] || [],
          labels: pauses["labels"] || [],
        }
      end
    end
  end
end

ActiveSupport.run_load_hooks(:good_job_setting, GoodJob::Setting)
