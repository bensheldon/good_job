# typed: true
# frozen_string_literal: true

module GoodJob
  #
  # Adds Postgres advisory locking capabilities to an ActiveRecord record.
  # For details on advisory locks, see the Postgres documentation:
  # - {https://www.postgresql.org/docs/current/explicit-locking.html#ADVISORY-LOCKS Advisory Locks Overview}
  # - {https://www.postgresql.org/docs/current/functions-admin.html#FUNCTIONS-ADVISORY-LOCKS Advisory Locks Functions}
  #
  # @example Add this concern to a +MyRecord+ class:
  #   class MyRecord < ActiveRecord::Base
  #     include Lockable
  #
  #     def my_method
  #       ...
  #     end
  #   end
  #
  # @requires_ancestor: GoodJob::BaseRecord
  module AdvisoryLockable
    extend ActiveSupport::Concern

    # Indicates an advisory lock is already held on a record by another
    # database session.
    RecordAlreadyAdvisoryLockedError = Class.new(StandardError)

    # Global hash function used to convert advisory lock key strings to bigints.
    # Defaults to "md5", which requires no PostgreSQL extensions.
    # Alternative sha* functions (e.g. "sha256") require the pgcrypto extension.
    # See +advisory_lock_bigint_sql+ for details on how this value is used.
    #
    # @example
    #   GoodJob::AdvisoryLockable.hash_function = "sha256"
    # pgcrypto digest() types; "md5", "hashtext", and "uuid_v5" have dedicated branches in +advisory_lock_bigint_sql+.
    DIGEST_HASH_FUNCTIONS = %w[sha1 sha224 sha256 sha384 sha512].freeze
    ADVISORY_LOCK_FUNCTION_PATTERN = /\Apg_(try_)?advisory_(xact_)?(un)?lock(_shared)?\z/

    class << self
      # Set the hash function used to convert advisory lock keys to bigints.
      # @param value The hash function name, e.g. +"md5"+ or +"sha256"+.
      #: ((String | Symbol) value) -> (String | Symbol)
      def hash_function=(value)
        @_hash_function = value
      end

      # The hash function used to convert advisory lock keys to bigints.
      #: () -> (String | Symbol)
      def hash_function
        @_hash_function ||= "md5"
      end
    end

    # Tracks advisory lock counts per connection per key for two purposes:
    #
    # 1. CTE phantom cleanup: The CTE-based locking query can sometimes
    #    have pg_try_advisory_lock evaluated more than once for the same
    #    row by the query planner, creating phantom re-entrant session
    #    locks. When a key has been CTE-locked, the final unlock uses
    #    advisory_unlock_key! to fully release any phantoms.
    #
    # 2. Xact lock awareness: Transaction-scoped locks (+pg_advisory_xact_lock+)
    #    are tracked because pg_locks cannot distinguish them from session
    #    locks. When an xact lock is active on the same key,
    #    advisory_unlock_key! cannot be used (it would loop forever), so
    #    cleanup falls back to looping pg_advisory_unlock until it returns
    #    false. Xact counts are pruned when no transaction is open on
    #    the connection (since xact locks release at the outermost COMMIT,
    #    not at savepoint release).
    #
    # Thread safety: a leased connection is only ever accessed by the
    # thread that leased it, so per-connection bookkeeping does not
    # require additional synchronization.
    #
    # Per-key structure: [session_count, xact_txns, cte]
    #   xact_txns: Array of TransactionRefs to AR transaction objects
    class AdvisoryLockCounter
      # A weak reference to an Active Record transaction. Unlike +WeakRef+,
      # which uses a class variable, this can be used from non-main Ractors.
      class TransactionRef
        # @param transaction The transaction to reference.
        #: (ActiveRecord::ConnectionAdapters::Transaction transaction) -> void
        def initialize(transaction)
          @ref = ObjectSpace::WeakMap.new
          @ref[:transaction] = transaction
        end

        # Whether the transaction is still referenced and open.
        #: () -> bool
        def open?
          transaction = @ref[:transaction]
          return false if transaction.nil?

          transaction.open?
        end
      end

      # Create an empty counter.
      #: () -> void
      def initialize
        if defined?(ObjectSpace::WeakKeyMap)
          # WeakKeyMap (Ruby 3.3+) holds weak keys with strong values:
          # entries are automatically removed when the connection is GC'd.
          @map = ObjectSpace::WeakKeyMap.new
          @use_object_id = false
        else
          # On older Rubies, key by object_id with a WeakRef to the
          # connection stored alongside the data. Stale entries (where
          # the WeakRef is dead) are pruned on every access.
          @map = {}
          @use_object_id = true
        end
      end

      # The lock counts for a connection, keyed by lock key.
      # @param conn The database connection.
      #: (ActiveRecord::ConnectionAdapters::AbstractAdapter conn) -> Hash[(String | Symbol | Numeric | Date | Time | bool), untyped]?
      def [](conn)
        if @use_object_id
          entry = @map[oid(conn)]
          return unless entry

          ref, counts = entry
          return counts if ref.weakref_alive? && ref.__getobj__.equal?(conn)

          @map.delete(oid(conn))
          nil
        else
          @map[conn]
        end
      end

      # Set the lock counts for a connection.
      # @param conn The database connection.
      # @param value The lock counts, keyed by lock key.
      #: (ActiveRecord::ConnectionAdapters::AbstractAdapter conn, Hash[(String | Symbol | Numeric | Date | Time | bool), untyped] value) -> Hash[(String | Symbol | Numeric | Date | Time | bool), untyped]
      def []=(conn, value)
        if @use_object_id
          @map[oid(conn)] = [WeakRef.new(conn), value]
        else
          @map[conn] = value
        end
      end

      # Remove the lock counts for a connection.
      # @param conn The database connection.
      #: (ActiveRecord::ConnectionAdapters::AbstractAdapter conn) -> void
      def delete(conn)
        if @use_object_id
          @map.delete(oid(conn))
          prune_stale_entries
        else
          @map.delete(conn)
        end
      end

      # Clear session-level lock bookkeeping for a connection, preserving
      # any active transaction-scoped lock entries.
      # @param conn The database connection.
      #: (ActiveRecord::ConnectionAdapters::AbstractAdapter conn) -> void
      def clear_session_locks(conn)
        counts = self[conn]
        return unless counts

        counts.each do |key, (_session_count, xact_txns, _cte)|
          if xact_txns.empty?
            counts.delete(key)
          else
            counts[key] = [0, xact_txns, false]
          end
        end
      end

      private

      # The object ID of a connection, used as a map key on older Rubies.
      #: (ActiveRecord::ConnectionAdapters::AbstractAdapter conn) -> Integer
      def oid(conn) = conn.object_id

      # Remove entries whose connections were garbage collected.
      #: () -> void
      def prune_stale_entries
        return unless @use_object_id

        @map.delete_if do |_oid, (ref, _counts)|
          !ref.weakref_alive?
        rescue WeakRef::RefError
          true
        end
      end

      public

      # Record a lock acquisition.
      # Per-key structure: [session_count, xact_txns, cte]
      #   xact_txns is an Array of TransactionRefs
      # @param conn The database connection.
      # @param key The lock key.
      # @param cte Whether the lock was acquired by a CTE query.
      # @param xact Whether the lock is transaction-scoped.
      #: (ActiveRecord::ConnectionAdapters::AbstractAdapter conn, (String | Symbol | Numeric | Date | Time | bool) key, ?cte: bool, ?xact: bool) -> [Integer, Array[TransactionRef], bool]
      def record_lock(conn, key, cte: false, xact: false)
        prune(conn)
        counts = self[conn] || (self[conn] = {})
        session_count, xact_txns, was_cte = counts[key] || [0, [], false]
        if xact
          xact_txns += [TransactionRef.new(conn.current_transaction)]
        else
          session_count += 1
        end
        counts[key] = [session_count, xact_txns, was_cte || cte]
      end

      # Record a lock release. Only session-level locks are released this way,
      # because transaction-level locks cannot be unlocked manually.
      # @param conn The database connection.
      # @param key The lock key.
      # @return The new session count, the active transaction lock count, and whether a CTE acquired the lock.
      #: (ActiveRecord::ConnectionAdapters::AbstractAdapter conn, (String | Symbol | Numeric | Date | Time | bool) key) -> [Integer, Integer, bool]
      def record_unlock(conn, key)
        prune(conn)
        counts = self[conn]
        return [0, 0, false] unless counts

        session_count, xact_txns, cte = counts[key] || [0, [], false]
        new_session_count = [session_count - 1, 0].max
        if new_session_count.zero? && xact_txns.empty?
          counts.delete(key)
        else
          counts[key] = [new_session_count, xact_txns, cte]
        end
        [new_session_count, xact_txns.size, cte]
      end

      # Lock counts for a specific key.
      # @param conn The database connection.
      # @param key The lock key.
      # @return The session count, the active transaction lock count, and whether a CTE acquired the lock.
      #: (ActiveRecord::ConnectionAdapters::AbstractAdapter conn, (String | Symbol | Numeric | Date | Time | bool) key) -> [Integer, Integer, bool]
      def counts_for(conn, key)
        prune(conn)
        entry = self[conn]&.dig(key)
        return [0, 0, false] unless entry

        session_count, xact_txns, cte = entry
        [session_count, xact_txns.size, cte]
      end

      # Remove xact entries whose transactions are no longer open
      # (committed, rolled back, or GC'd).
      # @param conn The database connection.
      #: (ActiveRecord::ConnectionAdapters::AbstractAdapter conn) -> void
      def prune(conn)
        counts = self[conn]
        return unless counts

        counts.each do |key, (session_count, xact_txns, cte)|
          live_txns = xact_txns.select(&:open?)

          if session_count.zero? && live_txns.empty?
            counts.delete(key)
          elsif live_txns.size != xact_txns.size
            counts[key] = [session_count, live_txns, cte]
          end
        end
      end
    end

    # Lock counts are tracked per connection, and connections are not shared
    # across Ractors, so each Ractor has its own counter.
    # @api private
    #: () -> AdvisoryLockCounter
    def self.advisory_lock_counts
      GoodJob::Ractors.local(:good_job_advisory_lock_counts) { AdvisoryLockCounter.new }
    end

    AREL_TABLE_NEW_KWARGS = Arel::Table.instance_method(:initialize).parameters.any? { |type, name| type == :key && name == :name }

    included do
      #: self as singleton(GoodJob::BaseRecord) & GoodJob::AdvisoryLockable::ClassMethods
      # Default column to be used when creating Advisory Locks
      class_attribute :advisory_lockable_column, instance_accessor: false, default: nil

      # Default Postgres function to be used for Advisory Locks
      class_attribute :advisory_lockable_function, default: "pg_try_advisory_lock"

      # Rails < 7.2 does not have lease_connection as a class method.
      define_singleton_method(:lease_connection) { connection } unless respond_to?(:lease_connection)

      # Rails < 7.2 does not have adapter_class as a class method, and adapter
      # quoting methods (quote_table_name, quote_column_name) are instance-only.
      # Provide a proxy that responds to those methods by delegating to a connection.
      unless respond_to?(:adapter_class)
        define_singleton_method(:adapter_class) do
          @_adapter_class ||= begin
            klass = self
            proxy = Object.new
            proxy.define_singleton_method(:quote_table_name) { |name| klass.connection_pool.with_connection { |c| c.quote_table_name(name) } }
            proxy.define_singleton_method(:quote_column_name) { |name| klass.connection_pool.with_connection { |c| c.quote_column_name(name) } }
            proxy
          end
        end
      end

      # Joins the current query with Postgres's +pg_locks+ table (it provides
      # data about existing locks) such that each row in the main query joins
      # to all the advisory locks associated with that row.
      #
      # For details on +pg_locks+, see
      # {https://www.postgresql.org/docs/current/view-pg-locks.html}.
      # @!method joins_advisory_locks(column: _advisory_lockable_column)
      # @!scope class
      # @param column [String, Symbol] column values to Advisory Lock against
      # @return [ActiveRecord::Relation]
      # @example Get the records that have a session awaiting a lock:
      #   MyLockableRecord.joins_advisory_locks.where("pg_locks.granted = ?", false)
      scope :joins_advisory_locks, (lambda do |column: _advisory_lockable_column|
        quoted_column = adapter_class.quote_column_name(column)
        joins(<<~SQL.squish)
          LEFT JOIN pg_locks ON pg_locks.locktype = 'advisory'
            AND pg_locks.objsubid = 1
            AND pg_locks.classid = #{advisory_lock_classid_sql("#{_quoted_table_name_string} || '-' || #{quoted_table_name}.#{quoted_column}::text")}
            AND pg_locks.objid = #{advisory_lock_objid_sql("#{_quoted_table_name_string} || '-' || #{quoted_table_name}.#{quoted_column}::text")}
        SQL
      end)

      # Joins the current query with Postgres's +pg_locks+ table AND SELECTs the resulting columns
      # @!method joins_advisory_locks(column: _advisory_lockable_column)
      # @!scope class
      # @param column [String, Symbol] column values to Advisory Lock against
      # @return [ActiveRecord::Relation]
      scope :includes_advisory_locks, (lambda do |column: _advisory_lockable_column|
        owns_advisory_lock_sql = "#{adapter_class.quote_table_name('pg_locks')}.#{adapter_class.quote_column_name('pid')} = pg_backend_pid() AS owns_advisory_lock"
        joins_advisory_locks(column: column).select("#{quoted_table_name}.*, #{adapter_class.quote_table_name('pg_locks')}.locktype, #{owns_advisory_lock_sql}")
      end)

      # Find records that do not have an advisory lock on them.
      # @!method advisory_unlocked(column: _advisory_lockable_column)
      # @!scope class
      # @param column [String, Symbol] column values to Advisory Lock against
      # @return [ActiveRecord::Relation]
      scope :advisory_unlocked, ->(column: _advisory_lockable_column) { joins_advisory_locks(column: column).where(pg_locks: { locktype: nil }) }

      # Find records that have an advisory lock on them.
      # @!method advisory_locked(column: _advisory_lockable_column)
      # @!scope class
      # @param column [String, Symbol] column values to Advisory Lock against
      # @return [ActiveRecord::Relation]
      scope :advisory_locked, ->(column: _advisory_lockable_column) { joins_advisory_locks(column: column).where.not(pg_locks: { locktype: nil }) }

      # Find records with advisory locks owned by the current Postgres
      # session/connection.
      # @!method advisory_locked(column: _advisory_lockable_column)
      # @!scope class
      # @param column [String, Symbol] column values to Advisory Lock against
      # @return [ActiveRecord::Relation]
      scope :owns_advisory_locked, ->(column: _advisory_lockable_column) { joins_advisory_locks(column: column).where('"pg_locks"."pid" = pg_backend_pid()') }

      # Whether an advisory lock should be acquired in the same transaction
      # that created the record.
      #
      # This helps prevent another thread or database session from acquiring a
      # lock on the record between the time you create it and the time you
      # request a lock, since other sessions will not be able to see the new
      # record until the transaction that creates it is completed (at which
      # point you have already acquired the lock).
      #
      # @example
      #   record = MyLockableRecord.create(create_with_advisory_lock: true)
      #   record.advisory_locked?
      #   => true
      #
      # @return [Boolean, nil]
      attr_accessor :create_with_advisory_lock

      after_create lambda {
        #: self as GoodJob::BaseRecord & GoodJob::AdvisoryLockable
        advisory_lock || begin
          errors.add(_advisory_lockable_class._advisory_lockable_column, "Failed to acquire advisory lock: #{lockable_key}")
          raise ActiveRecord::RecordInvalid # do not reference the record because it can cause I18n missing translation error
        end
      }, if: :create_with_advisory_lock
    end

    # Class methods added to the including model.
    # @requires_ancestor: singleton(GoodJob::BaseRecord)
    module ClassMethods
      # Acquires advisory locks on the selected records via a CTE query
      # with +pg_try_advisory_lock+ in the WHERE clause.
      #
      # Without a block, returns an ActiveRecord::Relation of the locked records.
      # The caller is responsible for releasing the locks.
      #
      # With a block, locks the records, yields them, and releases the locks
      # when the block completes (like the previous +with_advisory_lock+).
      #
      # @param column column values to Advisory Lock against
      # @param function Postgres Advisory Lock function name to use
      # @param select_limit limit on candidates to attempt locking
      # @param connection Connection to lock with when no block is given.
      # @param unlock_session Whether to unlock all advisory locks in the session afterwards. Only used with a block.
      # @yield the records that were successfully locked.
      # @return The block result, or the relation when no block is given.
      #: (?column: (String | Symbol), ?function: String, ?select_limit: Integer?, ?connection: ActiveRecord::ConnectionAdapters::AbstractAdapter?, ?unlock_session: bool)
      #|  ?{ (Array[untyped]) -> untyped } -> untyped
      def advisory_lock(column: _advisory_lockable_column, function: advisory_lockable_function, select_limit: nil, connection: nil, unlock_session: false, &block)
        if block
          connection_pool.with_connection do |conn|
            records = advisory_lock(column: column, function: function, select_limit: select_limit, connection: conn).to_a
            records.each { |record| record_advisory_lock(conn, record.lockable_column_key(column: column), cte: true) }

            begin
              unscoped { yield(records) }
            ensure
              if unlock_session
                advisory_unlock_session(connection: conn)
              else
                unlock_function = advisory_unlockable_function(function)
                if unlock_function
                  records.each do |record|
                    record.advisory_unlock(key: record.lockable_column_key(column: column), function: unlock_function, connection: conn)
                  end
                end
              end
            end
          end
        else
          connection || lease_connection # ensure a sticky connection; advisory locks are session-scoped and must outlive this query
          original_query = all

          primary_key_for_select = primary_key.to_sym
          column_for_select = column.to_sym

          cte_table = arel_table_for(:rows)
          cte_query = original_query.except(:limit)
          cte_query = if primary_key_for_select == column_for_select
                        cte_query.select(primary_key_for_select)
                      else
                        cte_query.select(primary_key_for_select, column_for_select)
                      end
          cte_query = cte_query.limit(select_limit) if select_limit
          cte_type = supports_cte_materialization_specifiers? ? :MATERIALIZED : :""
          composed_cte = Arel::Nodes::As.new(cte_table, Arel::Nodes::UnaryOperation.new(cte_type, cte_query.arel))

          lock_condition = "#{advisory_lock_function_sql(function)}(#{advisory_lock_bigint_sql("#{_quoted_table_name_string} || '-' || #{adapter_class.quote_table_name(cte_table.name)}.#{adapter_class.quote_column_name(column)}::text")})"
          query = cte_table.project(cte_table[:id])
                           .with(composed_cte)
                           .where(defined?(Arel::Nodes::BoundSqlLiteral) ? Arel::Nodes::BoundSqlLiteral.new(lock_condition, [], {}) : Arel::Nodes::SqlLiteral.new(lock_condition))

          limit = original_query.arel.ast.limit
          query.limit = limit.value if limit.present?

          # ARRAY() runs the locking subquery once; with IN, some query plans rerun it (and relock) for every row.
          locked_ids = Arel::Nodes::NamedFunction.new("ARRAY", [query.ast])
          unscoped.where(Arel::Nodes::InfixOperation.new("=", arel_table[primary_key], Arel::Nodes::NamedFunction.new("ANY", [locked_ids]))).merge(original_query.only(:order))
        end
      end

      # Lock the selected records and yield them.
      # @deprecated Use {.advisory_lock} with a block instead.
      # @param kwargs Options for {.advisory_lock}.
      # @yield the records that were successfully locked.
      # @return the block result.
      #: (**untyped kwargs) ?{ (Array[untyped]) -> untyped } -> untyped
      def with_advisory_lock(**kwargs, &block)
        raise ArgumentError, "Must provide a block" unless block

        advisory_lock(**kwargs, &block)
      end

      # Acquires an advisory lock on this record if it is not already locked by
      # another database session. Be careful to ensure you release the lock when
      # you are done with {#advisory_unlock_key} to release all remaining locks.
      # @param key Key to Advisory Lock against
      # @param function Postgres Advisory Lock function name to use
      # @param connection Connection to lock with when no block is given.
      # @yield Runs while the lock is held.
      # @return The block result, or whether the lock was acquired when no block is given.
      #: ((String | Symbol | Numeric | Date | Time | bool) key, ?function: String, ?connection: ActiveRecord::ConnectionAdapters::AbstractAdapter?) ?{ () -> untyped } -> untyped
      def advisory_lock_key(key, function: advisory_lockable_function, connection: nil, &block)
        query = if function.include? "_try_"
                  <<~SQL.squish
                    SELECT #{advisory_lock_function_sql(function)}(#{advisory_lock_bigint_sql('$1::text')}) AS locked
                  SQL
                else
                  <<~SQL.squish
                    SELECT #{advisory_lock_function_sql(function)}(#{advisory_lock_bigint_sql('$1::text')})::text AS locked
                  SQL
                end

        binds = [
          ActiveRecord::Relation::QueryAttribute.new('key', key, ActiveRecord::Type::String.new),
        ]

        xact = function.include?("_xact_")

        if block_given?
          connection_pool.with_connection do |conn|
            locked = conn.exec_query(pg_or_jdbc_query(query), 'GoodJob::Lockable Advisory Lock', binds).first['locked']
            return nil unless locked

            record_advisory_lock(conn, key, xact: xact)

            begin
              yield
            ensure
              unlock_function = advisory_unlockable_function(function)
              _advisory_unlock_key_once(key, function: unlock_function, connection: conn) if unlock_function
            end
          end
        else
          conn = connection || lease_connection
          result = conn.exec_query(pg_or_jdbc_query(query), 'GoodJob::Lockable Advisory Lock', binds).first['locked']
          record_advisory_lock(conn, key, xact: xact) if result
          result
        end
      end

      # Releases an advisory lock on this record if it is locked by this database
      # session. Note that advisory locks stack, so you must call
      # {#advisory_unlock} and {#advisory_lock} the same number of times.
      #
      # When the bookkeeping indicates this is the final session unlock for a
      # CTE-acquired lock, delegates to {.advisory_unlock_key!} to fully release
      # any phantom re-entrant locks from the query planner.
      #
      # @param key Key to lock against
      # @param function Postgres Advisory Lock function name to use
      # @param connection Connection that holds the lock
      # @return whether the lock was released.
      #: ((String | Symbol | Numeric | Date | Time | bool) key, ?function: String?, ?connection: ActiveRecord::ConnectionAdapters::AbstractAdapter?) -> bool?
      def advisory_unlock_key(key, function: advisory_unlockable_function, connection: nil)
        conn = connection || lease_connection
        session_count, _xact_count, cte = AdvisoryLockable.advisory_lock_counts.counts_for(conn, key)

        if session_count <= 1 && cte
          advisory_unlock_key!(key, function: function, connection: conn)
        else
          _advisory_unlock_key_once(key, function: function, connection: conn)
        end
      end

      # Releases all advisory locks for the given key held by the current
      # database session, calling pg_advisory_unlock until the lock is fully
      # released. Uses bookkeeping to choose the right strategy:
      #
      # - When an xact lock is also held on the same key, +owns_advisory_lock_key?+
      #   would always return true (pg_locks cannot distinguish session vs xact locks),
      #   so instead it loops +pg_advisory_unlock+ until it returns false. The final
      #   call that hits the xact lock will return false and generate a Postgres
      #   WARNING; this is unavoidable.
      # - Otherwise, loops while +owns_advisory_lock_key?+ to safely release all
      #   session-level re-entrant locks.
      #
      # @param key Key to unlock
      # @param function Postgres Advisory Lock function name to use
      # @param connection Connection that holds the lock
      #: ((String | Symbol | Numeric | Date | Time | bool) key, ?function: String?, ?connection: ActiveRecord::ConnectionAdapters::AbstractAdapter?) -> nil
      def advisory_unlock_key!(key, function: advisory_unlockable_function, connection: nil)
        conn = connection || lease_connection
        _, xact_count, = AdvisoryLockable.advisory_lock_counts.counts_for(conn, key)

        if xact_count.positive?
          # An active xact lock on the same key means owns_advisory_lock_key? will
          # always return true. Loop pg_advisory_unlock until it returns false.
          nil while _advisory_unlock_key_once(key, function: function, connection: conn)
        else
          _advisory_unlock_key_once(key, function: function, connection: conn) while owns_advisory_lock_key?(key, connection: conn)
        end
      end

      private

      # Arel::Table.new has different parameters depending on Rails version.
      # New version expects keyword arguments for the name while the old version expects a positional argument.
      # This method creates a new Arel::Table instance with the correct parameters.
      # @param name The table name.
      #: (Symbol name) -> Arel::Table
      def arel_table_for(name)
        AREL_TABLE_NEW_KWARGS ? Arel::Table.new(name: name) : Arel::Table.new(name)
      end

      # Executes a single pg_advisory_unlock call and updates bookkeeping.
      # Used by {.advisory_unlock_key} and {.advisory_unlock_key!} to avoid
      # mutual recursion when CTE-aware cleanup is needed.
      # @param key Key to unlock
      # @param function Postgres Advisory Lock unlock function name
      # @param connection Connection that holds the lock
      # @return whether the lock was released
      #: ((String | Symbol | Numeric | Date | Time | bool) key, function: String?, connection: ActiveRecord::ConnectionAdapters::AbstractAdapter) -> bool
      def _advisory_unlock_key_once(key, function:, connection:)
        raise ArgumentError, "Cannot unlock transactional locks" if function&.include? "_xact_"
        raise ArgumentError, "No unlock function provided" if function.blank?

        query = <<~SQL.squish
          SELECT #{advisory_lock_function_sql(function)}(#{advisory_lock_bigint_sql('$1::text')}) AS unlocked
        SQL
        binds = [
          ActiveRecord::Relation::QueryAttribute.new('key', key, ActiveRecord::Type::String.new),
        ]
        result = connection.exec_query(pg_or_jdbc_query(query), 'GoodJob::Lockable Advisory Unlock', binds).first['unlocked']
        record_advisory_unlock(connection, key)
        result
      end

      public

      # Tests whether the provided key has an advisory lock on it.
      # @param key Key to test lock against
      #: ((String | Symbol | Numeric | Date | Time | bool) key) -> bool
      def advisory_locked_key?(key)
        query = <<~SQL.squish
          SELECT 1 AS one
          FROM pg_locks
          WHERE pg_locks.locktype = 'advisory'
            AND pg_locks.objsubid = 1
            AND pg_locks.classid = #{advisory_lock_classid_sql('$1::text')}
            AND pg_locks.objid = #{advisory_lock_objid_sql('$2::text')}
          LIMIT 1
        SQL
        binds = [
          ActiveRecord::Relation::QueryAttribute.new('key', key, ActiveRecord::Type::String.new),
          ActiveRecord::Relation::QueryAttribute.new('key', key, ActiveRecord::Type::String.new),
        ]
        connection_pool.with_connection { |conn| conn.exec_query(pg_or_jdbc_query(query), 'GoodJob::Lockable Advisory Locked?', binds).any? }
      end

      # Tests whether this record is locked by the current database session.
      # @param key Key to test lock against
      # @param connection Connection to check
      #: ((String | Symbol | Numeric | Date | Time | bool) key, ?connection: ActiveRecord::ConnectionAdapters::AbstractAdapter?) -> bool
      def owns_advisory_lock_key?(key, connection: nil)
        query = <<~SQL.squish
          SELECT 1 AS one
          FROM pg_locks
          WHERE pg_locks.locktype = 'advisory'
            AND pg_locks.objsubid = 1
            AND pg_locks.classid = #{advisory_lock_classid_sql('$1::text')}
            AND pg_locks.objid = #{advisory_lock_objid_sql('$2::text')}
            AND pg_locks.pid = pg_backend_pid()
          LIMIT 1
        SQL
        binds = [
          ActiveRecord::Relation::QueryAttribute.new('key', key, ActiveRecord::Type::String.new),
          ActiveRecord::Relation::QueryAttribute.new('key', key, ActiveRecord::Type::String.new),
        ]
        (connection || lease_connection).exec_query(pg_or_jdbc_query(query), 'GoodJob::Lockable Owns Advisory Lock?', binds).any?
      end

      # The column to lock against, defaulting to the primary key.
      #: () -> (String | Symbol)
      def _advisory_lockable_column
        advisory_lockable_column || primary_key
      end

      # Converts a SQL string expression to a 64-bit integer (bigint) for use as
      # a Postgres advisory lock key.
      #
      # By default uses md5 to hash the string to a 128-bit digest, then takes the
      # first 64 bits as a bigint. md5 is used for its wide availability (no
      # PostgreSQL extensions required) and good bit distribution—not for any
      # cryptographic property.
      #
      # The hash function can be configured globally via +GoodJob::AdvisoryLockable.hash_function=+.
      # - "md5" (default): no extensions required.
      # - "hashtext": PostgreSQL's internal 32-bit hash; no extensions required.
      # - "uuid_v5": requires the uuid-ossp extension.
      # - sha* (e.g. "sha256"): requires the pgcrypto extension.
      # @param value_sql SQL expression for the lock key.
      # @return SQL expression for the bigint lock key.
      #: (String value_sql) -> String
      def advisory_lock_bigint_sql(value_sql)
        case GoodJob::AdvisoryLockable.hash_function.to_s.downcase
        when "md5"
          # md5 produces 32 hex chars; take first 16 (64 bits) and interpret as bigint
          "('x' || substr(md5(#{value_sql}), 1, 16))::bit(64)::bigint"
        when "hashtext"
          # hashtext is PostgreSQL's internal non-cryptographic 32-bit hash function,
          # cast to bigint for use as a 64-bit advisory lock key
          "hashtext((#{value_sql})::text)::bigint"
        when "uuid_v5"
          # uuid_generate_v5 hashes the input with a namespace UUID using SHA-1.
          # The DNS namespace UUID (6ba7b810-9dad-11d1-80b4-00c04fd430c8) is a stable
          # constant defined by RFC 4122. Requires the uuid-ossp extension.
          "('x' || substr(replace(uuid_generate_v5('6ba7b810-9dad-11d1-80b4-00c04fd430c8'::uuid, (#{value_sql})::text)::text, '-', ''), 1, 16))::bit(64)::bigint"
        else
          # pgcrypto's digest() supports sha1, sha224, sha256, sha384, sha512
          digest_type = GoodJob::AdvisoryLockable.hash_function.to_s.downcase
          raise ArgumentError, "Unsupported advisory lock hash function: #{digest_type.inspect}" unless DIGEST_HASH_FUNCTIONS.include?(digest_type)

          "('x' || substr(encode(digest((#{value_sql})::text, '#{digest_type}'), 'hex'), 1, 16))::bit(64)::bigint"
        end
      end

      # Validates a Postgres advisory lock function name before it is interpolated into SQL.
      # @param function The function name.
      # @return The validated function name.
      #: ((String | Symbol) function) -> String
      def advisory_lock_function_sql(function)
        function = function.to_s
        raise ArgumentError, "Unsupported advisory lock function: #{function.inspect}" unless ADVISORY_LOCK_FUNCTION_PATTERN.match?(function)

        function
      end

      # Extracts the upper 32 bits of the advisory lock bigint, used as +classid+ in pg_locks.
      # @param value_sql SQL expression for the lock key.
      #: (String value_sql) -> String
      def advisory_lock_classid_sql(value_sql)
        "substring((#{advisory_lock_bigint_sql(value_sql)})::bit(64) from 1 for 32)::bit(32)::int"
      end

      # Extracts the lower 32 bits of the advisory lock bigint, used as +objid+ in pg_locks.
      # @param value_sql SQL expression for the lock key.
      #: (String value_sql) -> String
      def advisory_lock_objid_sql(value_sql)
        "substring((#{advisory_lock_bigint_sql(value_sql)})::bit(64) from 33 for 32)::bit(32)::int"
      end

      # The table name as a quoted SQL string literal.
      # @param name The table name, defaulting to this model's table.
      #: (?String? name) -> String
      def _quoted_table_name_string(name = nil)
        "'#{(name || table_name).gsub("'", "''")}'"
      end

      # Whether the database supports +MATERIALIZED+ in CTEs. Postgres 12 and later support it.
      #: () -> bool
      def supports_cte_materialization_specifiers?
        return @_supports_cte_materialization_specifiers if defined?(@_supports_cte_materialization_specifiers)

        @_supports_cte_materialization_specifiers = connection_pool.with_connection { |conn| conn.postgresql_version >= 120000 }
      end

      # Record a lock acquisition in the lock counter.
      # @param conn The database connection.
      # @param key The lock key.
      # @param cte Whether the lock was acquired by a CTE query.
      # @param xact Whether the lock is transaction-scoped.
      #: (ActiveRecord::ConnectionAdapters::AbstractAdapter conn, (String | Symbol | Numeric | Date | Time | bool) key, ?cte: bool, ?xact: bool) -> void
      def record_advisory_lock(conn, key, cte: false, xact: false)
        AdvisoryLockable.advisory_lock_counts.record_lock(conn, key, cte: cte, xact: xact)
      end

      # Record a lock release in the lock counter.
      # @param conn The database connection.
      # @param key The lock key.
      #: (ActiveRecord::ConnectionAdapters::AbstractAdapter conn, (String | Symbol | Numeric | Date | Time | bool) key) -> void
      def record_advisory_unlock(conn, key)
        AdvisoryLockable.advisory_lock_counts.record_unlock(conn, key)
      end

      # Remove lock counts for transactions that are no longer open.
      # @param conn The database connection.
      #: (ActiveRecord::ConnectionAdapters::AbstractAdapter conn) -> void
      def prune_advisory_locks(conn)
        AdvisoryLockable.advisory_lock_counts.prune(conn)
      end

      # Postgres advisory unlocking function for the class
      # @param function name of advisory lock or unlock function
      # @return The unlock function name, or +nil+ for transaction-scoped locks.
      #: (?String function) -> String?
      def advisory_unlockable_function(function = advisory_lockable_function)
        return nil if function.include? "_xact_" # Cannot unlock transactional locks

        function.to_s.sub("_lock", "_unlock").sub("_try_", "_")
      end

      # Unlocks all session-level advisory locks active in the current
      # database session/connection. Transaction-scoped locks are unaffected
      # (they release at COMMIT).
      # @param connection Connection to unlock
      # @return The result of +pg_advisory_unlock_all()+.
      #: (?connection: ActiveRecord::ConnectionAdapters::AbstractAdapter?) -> untyped
      def advisory_unlock_session(connection: nil)
        conn = connection || lease_connection
        AdvisoryLockable.advisory_lock_counts.clear_session_locks(conn)
        conn.exec_query("SELECT pg_advisory_unlock_all()::text AS unlocked", 'GoodJob::Lockable Unlock Session').first[:unlocked]
      end

      # Converts SQL query strings between PG-compatible and JDBC-compatible syntax
      # @param query The SQL query.
      # @return The query in the syntax of the current database driver.
      #: (String query) -> String
      def pg_or_jdbc_query(query)
        if Concurrent.on_jruby?
          # Replace $1 bind parameters with ?
          query.gsub(/\$\d*/, '?')
        else
          query
        end
      end
    end

    # Acquires an advisory lock on this record if it is not already locked by
    # another database session.
    #
    # Without a block, acquires the lock and returns true/false. The caller
    # is responsible for releasing with {#advisory_unlock}.
    #
    # With a block, acquires the lock (raising {RecordAlreadyAdvisoryLockedError}
    # if it cannot), yields, and releases the lock when the block completes.
    #
    # @param key Key to Advisory Lock against
    # @param function Postgres Advisory Lock function name to use
    # @param connection Connection to lock with
    # @yield Runs while the lock is held.
    # @raise [RecordAlreadyAdvisoryLockedError] if a block is given and the lock is not acquired.
    # @return The block result, or whether the lock was acquired when no block is given.
    #: (?key: (String | Symbol), ?function: String, ?connection: ActiveRecord::ConnectionAdapters::AbstractAdapter?) ?{ () -> untyped } -> untyped
    def advisory_lock(key: lockable_key, function: advisory_lockable_function, connection: nil, &block)
      if block
        acquired = false #: bool
        result = _advisory_lockable_class.advisory_lock_key(key, function: function, connection: connection) do
          acquired = true
          yield
        end
        raise RecordAlreadyAdvisoryLockedError unless acquired

        result
      else
        _advisory_lockable_class.advisory_lock_key(key, function: function, connection: connection)
      end
    end

    # Releases an advisory lock on this record if it is locked by this database
    # session. Note that advisory locks stack, so you must call
    # {#advisory_unlock} and {#advisory_lock} the same number of times.
    # @param key Key to lock against
    # @param function Postgres Advisory Lock function name to use
    # @param connection Connection that holds the lock
    # @return whether the lock was released.
    #: (?key: (String | Symbol), ?function: String?, ?connection: ActiveRecord::ConnectionAdapters::AbstractAdapter?) -> bool?
    def advisory_unlock(key: lockable_key, function: _advisory_lockable_class.advisory_unlockable_function(advisory_lockable_function), connection: nil)
      _advisory_lockable_class.advisory_unlock_key(key, function: function, connection: connection || _advisory_lockable_class.lease_connection)
    end

    # Acquires an advisory lock on this record or raises
    # {RecordAlreadyAdvisoryLockedError} if it is already locked by another
    # database session.
    # @param key Key to lock against
    # @param function Postgres Advisory Lock function name to use
    # @param connection Connection to lock with
    # @raise [RecordAlreadyAdvisoryLockedError]
    # @return +true+, or an empty string when +function+ is a blocking lock function such as +pg_advisory_lock+.
    #: (?key: (String | Symbol), ?function: String, ?connection: ActiveRecord::ConnectionAdapters::AbstractAdapter?) -> (true | String)
    def advisory_lock!(key: lockable_key, function: advisory_lockable_function, connection: nil)
      advisory_lock(key: key, function: function, connection: connection) || raise(RecordAlreadyAdvisoryLockedError)
    end

    # Lock this record, yield, and release the lock.
    # @deprecated Use {#advisory_lock} with a block instead.
    # @param key Key to lock against
    # @param function Postgres Advisory Lock function name to use
    # @yield Runs while the lock is held.
    # @return the block result.
    #: (?key: (String | Symbol), ?function: String) ?{ () -> untyped } -> untyped
    def with_advisory_lock(key: lockable_key, function: advisory_lockable_function, &block)
      raise ArgumentError, "Must provide a block" unless block

      advisory_lock(key: key, function: function, &block)
    end

    # Tests whether this record has an advisory lock on it.
    # @param key Key to test lock against
    #: (?key: (String | Symbol)) -> bool
    def advisory_locked?(key: lockable_key)
      _advisory_lockable_class.advisory_locked_key?(key)
    end

    # Tests whether this record does not have an advisory lock on it.
    # @param key Key to test lock against
    #: (?key: (String | Symbol)) -> bool
    def advisory_unlocked?(key: lockable_key)
      !advisory_locked?(key: key)
    end

    # Tests whether this record is locked by the current database session.
    # @param key Key to test lock against
    #: (?key: (String | Symbol)) -> bool
    def owns_advisory_lock?(key: lockable_key)
      _advisory_lockable_class.owns_advisory_lock_key?(key)
    end

    # Tests whether +connection+ currently holds the advisory lock for this record.
    # Checks both that the connection is still active and that the local bookkeeping
    # records a lock acquired on it. Does not query the database.
    # @param connection Connection to check
    # @param key Advisory lock key to check
    #: (ActiveRecord::ConnectionAdapters::AbstractAdapter? connection, ?key: (String | Symbol)) -> bool
    def advisory_lock_active_on?(connection, key: lockable_key)
      return false unless connection&.active?

      AdvisoryLockable.advisory_lock_counts.counts_for(connection, key).first.positive?
    end

    # Releases all advisory locks on the record that are held by the current
    # database session.
    # @param key Key to lock against
    # @param function Postgres Advisory Lock function name to use
    #: (?key: (String | Symbol), ?function: String?) -> void
    def advisory_unlock!(key: lockable_key, function: _advisory_lockable_class.advisory_unlockable_function)
      _advisory_lockable_class.advisory_unlock_key!(key, function: function)
    end

    # Default Advisory Lock key
    #: () -> String
    def lockable_key
      lockable_column_key
    end

    # Default Advisory Lock key for column-based locking
    # @param column The column whose value is part of the key.
    #: (?column: (String | Symbol)) -> String
    def lockable_column_key(column: _advisory_lockable_class._advisory_lockable_column)
      "#{_advisory_lockable_class.table_name}-#{self[column]}"
    end

    delegate :pg_or_jdbc_query, to: :class

    private

    # The including class, typed with the class methods added by this concern.
    #: () -> (singleton(GoodJob::BaseRecord) & GoodJob::AdvisoryLockable::ClassMethods)
    def _advisory_lockable_class
      self.class #: as singleton(GoodJob::BaseRecord) & GoodJob::AdvisoryLockable::ClassMethods
    end
  end
end
