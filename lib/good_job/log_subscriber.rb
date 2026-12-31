# typed: true
# frozen_string_literal: true

require "active_support/log_subscriber"
require "active_support/logger"
require "active_support/tagged_logging"
require "stringio"

module GoodJob
  #
  # Listens to GoodJob notifications and logs them.
  #
  # Each method corresponds to the name of a notification. For example, when
  # the {Scheduler} shuts down, it sends a notification named
  # +"scheduler_shutdown.good_job"+ and the {#scheduler_shutdown} method will
  # be called here. See the
  # {https://api.rubyonrails.org/classes/ActiveSupport/LogSubscriber.html ActiveSupport::LogSubscriber}
  # documentation for more.
  #
  class LogSubscriber < ActiveSupport::LogSubscriber
    # @!group Notifications

    # @!macro notification_responder
    #   Responds to the +$0.good_job+ notification.
    #   @param event The notification event.

    # @!macro notification_responder
    #: (ActiveSupport::Notifications::Event event) -> void
    def finished_timer_task(event)
      exception = event.payload[:error]
      return unless exception

      error do
        "GoodJob error: #{exception.class}: #{exception}\n #{exception.backtrace}"
      end
    end

    # @!macro notification_responder
    #: (ActiveSupport::Notifications::Event event) -> void
    def finished_job_task(event)
      exception = event.payload[:error]
      return unless exception

      error do
        "GoodJob error: #{exception.class}: #{exception}\n #{exception.backtrace}"
      end
    end

    # @!macro notification_responder
    #: (ActiveSupport::Notifications::Event event) -> void
    def scheduler_create_pool(event)
      max_threads = event.payload[:max_threads]
      performer_name = event.payload[:performer_name]
      process_id = event.payload[:process_id]

      info(tags: [process_id]) do
        "GoodJob #{GoodJob::VERSION} started scheduler with queues=#{performer_name} max_threads=#{max_threads}."
      end
    end

    # @!macro notification_responder
    #: (ActiveSupport::Notifications::Event event) -> void
    def cron_manager_start(event)
      cron_entries = event.payload[:cron_entries]
      cron_jobs_count = cron_entries.size

      info do
        "GoodJob started cron with #{cron_jobs_count} #{'job'.pluralize(cron_jobs_count)}."
      end
    end

    # @!macro notification_responder
    #: (ActiveSupport::Notifications::Event event) -> void
    def scheduler_shutdown_start(event)
      process_id = event.payload[:process_id]

      info(tags: [process_id]) do
        "GoodJob shutting down scheduler..."
      end
    end

    # @!macro notification_responder
    #: (ActiveSupport::Notifications::Event event) -> void
    def scheduler_shutdown(event)
      process_id = event.payload[:process_id]

      info(tags: [process_id]) do
        "GoodJob scheduler is shut down."
      end
    end

    # @!macro notification_responder
    #: (ActiveSupport::Notifications::Event event) -> void
    def scheduler_shutdown_kill(event)
      process_id = event.payload[:process_id]

      warn(tags: [process_id]) do
        active_job_ids = event.payload.fetch(:active_job_ids, [])
        if active_job_ids.any?
          "GoodJob scheduler has been killed. The following Active Jobs were interrupted: #{active_job_ids.join(' ')}"
        else
          "GoodJob scheduler has been killed."
        end
      end
    end

    # @!macro notification_responder
    #: (ActiveSupport::Notifications::Event event) -> void
    def scheduler_restart_pools(event)
      process_id = event.payload[:process_id]

      info(tags: [process_id]) do
        "GoodJob scheduler has restarted."
      end
    end

    # @!macro notification_responder
    #: (ActiveSupport::Notifications::Event event) -> void
    def cluster_start(event)
      subprocesses = event.payload[:subprocesses]

      info do
        "GoodJob #{GoodJob::VERSION} started supervisor with subprocesses=#{subprocesses}."
      end
    end

    # @!macro notification_responder
    #: (ActiveSupport::Notifications::Event event) -> void
    def cluster_spawn(event)
      pid = event.payload[:pid]

      info do
        "GoodJob supervisor forked subprocess (PID: #{pid})."
      end
    end

    # @!macro notification_responder
    #: (ActiveSupport::Notifications::Event event) -> void
    def cluster_reap(event)
      pid = event.payload[:pid]
      status = event.payload[:status]
      signal = event.payload[:signal]

      info do
        exit_description = if signal
                             "signal: #{::Signal.signame(signal) || signal}"
                           else
                             "exit status: #{status.inspect}"
                           end
        "GoodJob supervisor reaped subprocess (PID: #{pid}, #{exit_description})."
      end
    end

    # @!macro notification_responder
    #: (ActiveSupport::Notifications::Event event) -> void
    def cluster_backoff(event)
      restart_count = event.payload[:restart_count]
      delay = event.payload[:delay]

      warn do
        "GoodJob supervisor is delaying the replacement of a repeatedly exiting subprocess by #{delay} seconds (consecutive unhealthy exits: #{restart_count})."
      end
    end

    # @!macro notification_responder
    #: (ActiveSupport::Notifications::Event event) -> void
    def cluster_shutdown(event) # rubocop:disable Lint/UnusedMethodArgument
      info do
        "GoodJob supervisor is shut down."
      end
    end

    # @!macro notification_responder
    #: (ActiveSupport::Notifications::Event event) -> void
    def subprocess_start(event)
      pid = event.payload[:pid]

      info do
        "GoodJob started subprocess (PID: #{pid})."
      end
    end

    # @!macro notification_responder
    #: (ActiveSupport::Notifications::Event event) -> void
    def subprocess_shutdown_start(event)
      pid = event.payload[:pid]

      info do
        "GoodJob shutting down subprocess (PID: #{pid})..."
      end
    end

    # @!macro notification_responder
    #: (ActiveSupport::Notifications::Event event) -> void
    def subprocess_shutdown(event)
      pid = event.payload[:pid]

      info do
        "GoodJob subprocess is shut down (PID: #{pid})."
      end
    end

    # @!macro notification_responder
    #: (ActiveSupport::Notifications::Event event) -> void
    def perform_job(event)
      job = event.payload[:job]
      process_id = event.payload[:process_id]
      thread_name = event.payload[:thread_name]

      info(tags: [process_id, thread_name]) do
        "Executed GoodJob #{job.id}"
      end
    end

    # @!macro notification_responder
    #: (ActiveSupport::Notifications::Event event) -> void
    def notifier_listen(event) # rubocop:disable Lint/UnusedMethodArgument
      info do
        "Notifier subscribed with LISTEN"
      end
    end

    # @!macro notification_responder
    #: (ActiveSupport::Notifications::Event event) -> void
    def notifier_notified(event)
      payload = event.payload[:payload]

      debug do
        "Notifier received payload: #{payload}"
      end
    end

    # @!macro notification_responder
    #: (ActiveSupport::Notifications::Event event) -> void
    def notifier_notify_error(event)
      exception = event.payload[:error]

      error do
        "Notifier errored: #{exception.class}: #{exception}\n #{exception.backtrace}"
      end
    end

    # @!macro notification_responder
    #: (ActiveSupport::Notifications::Event event) -> void
    def notifier_unlisten(event) # rubocop:disable Lint/UnusedMethodArgument
      info do
        "Notifier unsubscribed with UNLISTEN"
      end
    end

    # @!macro notification_responder
    #: (ActiveSupport::Notifications::Event event) -> void
    def cleanup_preserved_jobs(event)
      timestamp = event.payload[:timestamp]
      destroyed_records_count = event.payload[:destroyed_records_count]

      info do
        "GoodJob destroyed #{destroyed_records_count} preserved job execution #{'records'.pluralize(destroyed_records_count)}#{" finished before #{timestamp}" if timestamp}."
      end
    end

    # @!macro notification_responder
    #: (ActiveSupport::Notifications::Event event) -> void
    def enqueue_concurrency_limit_exceeded(event)
      job = event.payload[:job]
      key = event.payload[:key]
      limit = event.payload[:limit]

      info do
        "Aborted enqueue of #{job.class.name} (Job ID: #{job.job_id}) because the concurrency key '#{key}' has reached its enqueue limit of #{limit} #{'job'.pluralize(limit)}"
      end
    end

    # @!macro notification_responder
    #: (ActiveSupport::Notifications::Event event) -> void
    def enqueue_concurrency_throttle_exceeded(event)
      job = event.payload[:job]
      key = event.payload[:key]
      limit = event.payload[:limit]

      info do
        "Aborted enqueue of #{job.class.name} (Job ID: #{job.job_id}) because the concurrency key '#{key}' has reached its throttle limit of #{limit} #{'job'.pluralize(limit)}"
      end
    end

    # @!macro notification_responder
    #: (ActiveSupport::Notifications::Event event) -> void
    def enqueue_jobs_individually(event)
      jobs = event.payload[:jobs]

      info do
        "Enqueuing #{jobs.size} #{'job'.pluralize(jobs.size)} with enqueue concurrency limits individually instead of in bulk: #{jobs.map { |job| job.class.name }.uniq.join(', ')}"
      end
    end

    # @!macro notification_responder
    #: (ActiveSupport::Notifications::Event event) -> void
    def move_running_jobs_to_batch(event)
      jobs = event.payload[:jobs]
      batch_id = event.payload[:batch_id]

      warn do
        "Moved #{'job'.pluralize(jobs.size)} into batch #{batch_id} while another worker is running #{jobs.one? ? 'it' : 'them'}: " \
          "#{jobs.map { |job| "#{job.job_class} (#{job.id})" }.join(', ')}. " \
          "The batch may never finish. Enqueue jobs inside the batch instead: `batch.add { #{jobs.first.job_class}.perform_later }`"
      end
    end

    # @!macro notification_responder
    #: (ActiveSupport::Notifications::Event event) -> void
    def systemd_watchdog_start(event)
      interval = event.payload[:interval]

      info do
        "Pinging systemd watchdog every #{interval.round(1)} seconds"
      end
    end

    # @!macro notification_responder
    #: (ActiveSupport::Notifications::Event event) -> void
    def systemd_watchdog_error(event)
      exception = event.payload[:error]

      error do
        "Error pinging systemd: #{exception.class}: #{exception}\n #{exception.backtrace}"
      end
    end

    # @!endgroup

    # Get the logger associated with this {LogSubscriber} instance.
    # @return [Logger]
    delegate :logger, to: :'GoodJob::LogSubscriber'

    class << self
      # Tracks all loggers that {LogSubscriber} is writing to. You can write to
      # multiple logs by appending to this array. After updating it, you should
      # usually call {LogSubscriber.reset_logger} to make sure they are all
      # written to.
      #
      # Defaults to {GoodJob.logger}.
      # @example Write to STDOUT and to a file:
      #   GoodJob::LogSubscriber.loggers << ActiveSupport::TaggedLogging.new(ActiveSupport::Logger.new(STDOUT))
      #   GoodJob::LogSubscriber.loggers << ActiveSupport::TaggedLogging.new(ActiveSupport::Logger.new("log/my_logs.log"))
      #   GoodJob::LogSubscriber.reset_logger
      #: -> Array[untyped]
      def loggers
        @_loggers ||= [GoodJob.logger]
      end

      # Represents all the loggers attached to {LogSubscriber} with a single
      # logging interface. Writing to this logger is a shortcut for writing to
      # each of the loggers in {LogSubscriber.loggers}.
      #: -> (Logger | ActiveSupport::BroadcastLogger)
      def logger
        @_logger ||= if defined?(ActiveSupport::BroadcastLogger)
                       ActiveSupport::BroadcastLogger.new.tap { |broadcast| broadcast.broadcast_to(*loggers) }
                     else
                       logger = Logger.new(StringIO.new)
                       loggers.each do |each_logger|
                         logger.extend(ActiveSupport::Logger.broadcast(each_logger))
                       end
                       logger
                     end
      end

      # Reset {LogSubscriber.logger} and force it to rebuild a new shortcut to
      # all the loggers in {LogSubscriber.loggers}. You should usually call
      # this after modifying the {LogSubscriber.loggers} array.
      #: -> void
      def reset_logger
        @_logger = nil
      end

      # Builds {LogSubscriber.logger} so that it can be read from non-main
      # Ractors. A single logger is used directly because
      # +ActiveSupport::BroadcastLogger+ is not Ractor-shareable.
      #: -> void
      def prepare_for_sharing
        @_loggers = GoodJob::Ractors.make_shareable(loggers)
        @_logger = loggers.size == 1 ? loggers.first : GoodJob::Ractors.try_make_shareable(logger)
      end
    end

    private

    # Add "GoodJob" plus any specified tags to every
    # {ActiveSupport::TaggedLogging} logger in {LogSubscriber.loggers}. Tags
    # are only applicable inside the block passed to this method.
    # @param tags Extra tags to add to each tagged logger.
    # @yield Block to run with the tags applied.
    #: (*(String | Integer)? tags) { (?(Logger | ActiveSupport::BroadcastLogger)) -> void } -> void
    def tag_logger(*tags, &block)
      tags = tags.dup.unshift("GoodJob").compact
      good_job_tag = ["ActiveJob"].freeze

      self.class.loggers.inject(block) do |inner, each_logger|
        if each_logger.respond_to?(:tagged) && each_logger.try(:formatter).try(:current_tags).respond_to?(:include?)
          tags_for_logger = if each_logger.formatter.current_tags.include?("ActiveJob")
                              good_job_tag + tags
                            else
                              tags
                            end

          proc { each_logger.tagged(*tags_for_logger, &inner) }
        else
          inner
        end
      end.call
    end

    # Ensure that the standard logging methods include "GoodJob" as a tag and
    # that they include a second argument allowing callers to specify ad-hoc
    # tags to include in the message.
    #
    # For example, to include the tag "ForFunsies" on an +info+ message:
    #
    #     self.info("Some message", tags: ["ForFunsies"])
    #
    %w(info debug warn error fatal unknown).each do |level|
      class_eval <<-METHOD, __FILE__, __LINE__ + 1
        def #{level}(progname = nil, tags: [], &block)   # def info(progname = nil, tags: [], &block)
          return unless logger                           #   return unless logger
                                                         #
          tag_logger(*tags) do                           #   tag_logger(*tags) do
            logger.#{level}(progname, &block)            #     logger.info(progname, &block)
          end                                            #   end
        end                                              #
      METHOD
    end
  end
end
