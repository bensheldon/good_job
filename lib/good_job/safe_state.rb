# typed: true
# frozen_string_literal: true

module GoodJob
  # Execution-local storage with a compatibility fallback.
  # Uses ActiveSupport::IsolatedExecutionState on Rails 7.0+ (which respects
  # config.active_support.isolation_level = :fiber for Fiber-aware servers).
  # Falls back to Thread.current on older Rails.
  module SafeState
    # Read a value from execution-local storage.
    # @param key The storage key.
    # @return The stored value, or +nil+.
    #: (Symbol key) -> untyped
    def self.[](key)
      state[key]
    end

    # Write a value to execution-local storage.
    # @param key The storage key.
    # @param value The value to store.
    # @return The stored value.
    #: (Symbol key, untyped value) -> untyped
    def self.[]=(key, value)
      state[key] = value
    end

    # Remove a value from execution-local storage.
    # @param key The storage key.
    #: (Symbol key) -> void
    def self.delete(key)
      if defined?(ActiveSupport::IsolatedExecutionState)
        ActiveSupport::IsolatedExecutionState.delete(key)
      else
        Thread.current[key] = nil
      end
    end

    # The storage backend for the current Rails version.
    # @return The isolated execution state or the current thread.
    #: -> (singleton(ActiveSupport::IsolatedExecutionState) | Thread)
    def self.state
      if defined?(ActiveSupport::IsolatedExecutionState)
        ActiveSupport::IsolatedExecutionState
      else
        Thread.current
      end
    end
    private_class_method :state
  end
end
