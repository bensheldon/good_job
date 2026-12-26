# typed: true
# frozen_string_literal: true

module GoodJob
  # Base ActiveRecord class that all GoodJob models inherit from.
  # Parent class can be configured with +GoodJob.active_record_parent_class+.
  # @!parse
  #   class BaseRecord < ActiveRecord::Base; end
  class BaseRecord < ActiveRecordParentClass
    self.abstract_class = true
    self.strict_loading_by_default = false

    # Warns that GoodJob has pending database migrations.
    #: () -> nil
    def self.migration_pending_warning!
      GoodJob.deprecator.warn(<<~DEPRECATION)
        GoodJob has pending database migrations. To create the migration files, run:
            rails generate good_job:update
        To apply the migration files, run:
            rails db:migrate
      DEPRECATION
      nil
    end

    # Checks for whether the schema is up to date.
    # Can be overriden by child class.
    # @return Whether the table exists.
    #: () -> bool
    def self.migrated?
      return true if table_exists?

      migration_pending_warning!
      false
    end

    # Runs the block with self.logger silenced.
    # If self.logger is nil, simply runs the block.
    # @param silent Whether to silence the logger.
    # @yield The block to run.
    # @return The block's return value.
    #: [T] (?silent: bool) { (?(Logger | ActiveSupport::BroadcastLogger)) -> T } -> T
    def self.with_logger_silenced(silent: true, &block)
      # Assign to a local variable, just in case it's modified in another thread concurrently
      logger = self.logger
      if silent && logger.respond_to?(:silence)
        logger.silence(&block)
      else
        yield
      end
    end

    # Builds an Arel bind parameter for a query.
    # @param name The attribute name.
    # @param value The value to bind.
    # @param type_class The Active Model type class used to cast the value.
    #: (String name, untyped value, Class type_class) -> Arel::Nodes::BindParam
    def self.bind_value(name, value, type_class)
      Arel::Nodes::BindParam.new(ActiveRecord::Relation::QueryAttribute.new(name, value, type_class.new))
    end

    # Rails < 7.2 does not have lease_connection; connection is behaviorally equivalent.
    unless respond_to?(:lease_connection)
      # Returns the connection for this class.
      #: () -> ActiveRecord::ConnectionAdapters::AbstractAdapter
      def self.lease_connection
        connection
      end
    end
  end
end

ActiveSupport.run_load_hooks(:good_job_base_record, GoodJob::BaseRecord)
