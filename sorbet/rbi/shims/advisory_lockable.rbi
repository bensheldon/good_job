# typed: true

# Signatures for methods that GoodJob::AdvisoryLockable generates at runtime
# (class_attribute and scopes) and that Sorbet can't infer statically.

module GoodJob::AdvisoryLockable
  sig { returns(String) }
  def advisory_lockable_function; end

  module ClassMethods
    sig { returns(T.nilable(T.any(String, Symbol))) }
    def advisory_lockable_column; end

    sig { returns(String) }
    def advisory_lockable_function; end

    sig { returns(ActiveRecord::ConnectionAdapters::AbstractAdapter) }
    def lease_connection; end

    sig { params(column: T.any(String, Symbol)).returns(ActiveRecord::Relation) }
    def joins_advisory_locks(column: T.unsafe(nil)); end

    sig { params(column: T.any(String, Symbol)).returns(ActiveRecord::Relation) }
    def includes_advisory_locks(column: T.unsafe(nil)); end

    sig { params(column: T.any(String, Symbol)).returns(ActiveRecord::Relation) }
    def advisory_unlocked(column: T.unsafe(nil)); end

    sig { params(column: T.any(String, Symbol)).returns(ActiveRecord::Relation) }
    def advisory_locked(column: T.unsafe(nil)); end

    sig { params(column: T.any(String, Symbol)).returns(ActiveRecord::Relation) }
    def owns_advisory_locked(column: T.unsafe(nil)); end
  end
end
