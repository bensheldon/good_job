# typed: true
# frozen_string_literal: true

module GoodJob # :nodoc:
  #
  # Registers the process in the database while a {GoodJob::DedicatedConnection} is connected.
  # When the advisory lock heartbeat is enabled, the process record is advisory locked on that connection.
  #
  class ProcessHeartbeat
    # Seconds between refreshes of the process record (it is only written when stale)
    INTERVAL = 1

    # @param dedicated_connection Connection to register the process on.
    # @param capsule The capsule whose process is registered.
    # @param advisory_lock Whether to advisory lock the process record on the connection, which must then not be replaced on a schedule.
    #: (dedicated_connection: GoodJob::DedicatedConnection, ?capsule: GoodJob::Capsule, ?advisory_lock: bool) -> void
    def initialize(dedicated_connection:, capsule: GoodJob.capsule, advisory_lock: GoodJob.configuration.advisory_lock_heartbeat)
      @capsule = capsule
      @advisory_lock_heartbeat = advisory_lock
      @process_registered = false

      # A replacement connection doesn't re-register; the advisory lock heartbeat doesn't replace connections.
      dedicated_connection.on_connect { |generation, replacing| register_process(generation.value) unless replacing }
      dedicated_connection.on_disconnect { |generation, replaced| deregister_process(generation.value) unless replaced }
      dedicated_connection.every(INTERVAL) { |generation| refresh_process(generation.value) }
    end

    # Registers the current process.
    # @param connection Dedicated connection to hold the advisory lock.
    #: (ActiveRecord::ConnectionAdapters::AbstractAdapter connection) -> void
    def register_process(connection)
      GoodJob::Process.connection_pool.with_connection do
        @capsule.tracker.cleanup
        @capsule.tracker.register(with_advisory_lock: @advisory_lock_heartbeat, advisory_lock_connection: connection)
        @process_registered = true
      end
    end

    # Refreshes the process record on the dedicated connection. Inactive processes are cleaned up by the
    # {GoodJob::CapsuleTracker}'s own refresh, which uses a pooled connection off the reactor thread.
    # @param connection Dedicated connection.
    #: (ActiveRecord::ConnectionAdapters::AbstractAdapter connection) -> void
    def refresh_process(connection)
      GoodJob::Process.with_logger_silenced do
        @capsule.tracker.renew(connection: connection)
      end
    end

    # Deregisters the current process.
    # @param connection Dedicated connection holding the advisory lock.
    #: (ActiveRecord::ConnectionAdapters::AbstractAdapter connection) -> void
    def deregister_process(connection)
      return unless @process_registered

      # Acquire a pooled connection before the tracker mutex: job threads need that
      # mutex to finish their registrations and return their connections to the pool.
      with_heartbeat_connection(retry_checkout: true) do
        @capsule.tracker.unregister(with_advisory_lock: @advisory_lock_heartbeat, advisory_lock_connection: connection)
        @process_registered = false
      end
    end

    private

    # Runs the block while a pooled connection is checked out.
    # @param retry_checkout Whether to retry when no pooled connection is available.
    # @yield Runs while a pooled connection is checked out.
    #: (?retry_checkout: bool) { () -> void } -> void
    def with_heartbeat_connection(retry_checkout: false, &block)
      acquired = false #: bool
      begin
        GoodJob::Process.connection_pool.with_connection do
          acquired = true
          yield
        end
      rescue ActiveRecord::ConnectionTimeoutError
        raise if acquired

        # Keep the dedicated advisory connection alive until deregistration can
        # transfer remaining jobs to heartbeat liveness. Refreshes can wait a tick.
        retry if retry_checkout
      end
    end
  end
end
