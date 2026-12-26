# typed: true
# frozen_string_literal: true

module GoodJob
  # View helpers for the GoodJob dashboard.
  module ApplicationHelper
    # Explicit helper inclusion because ApplicationController inherits from the host app.
    #
    # We can't rely on +config.action_controller.include_all_helpers = true+ in the host app.
    include IconsHelper

    # Maximum length of an individual string rendered inside serialized params
    # and arguments on the dashboard, so very large payloads cannot stall the page.
    MAX_DISPLAY_STRING_LENGTH = 1_000

    CONCURRENCY_CLAIM_BADGE_CLASSES = {
      nil => "text-bg-secondary border border-secondary",
      granted: "text-bg-success border border-success",
      waiting: "bg-warning-subtle text-warning-emphasis border border-warning",
      promoted: "bg-info-subtle text-info-emphasis border border-info",
    }.freeze

    CONCURRENCY_CLAIM_ICONS = {
      granted: "lock_fill",
      waiting: "hourglass_split",
      promoted: "arrow_up_circle_fill",
    }.freeze

    # Renders a job's label as a badge. Labels on which the job has a concurrency claim
    # are colored and prefixed with an icon for the claim's state.
    # Claims are only shown when the job's +concurrency_claims+ are already loaded.
    # With +full: true+, the badge shows the full label and CSS clips it at the container width.
    # @param job The job that has the label.
    # @param label The label to render.
    # @param url The URL to link the badge to, if any.
    # @param full Whether to show the full label instead of truncating it.
    # @return The badge HTML.
    #: (GoodJob::Job job, String label, ?url: (String | Hash[Symbol, untyped])?, ?full: bool) -> ActiveSupport::SafeBuffer
    def job_label_badge(job, label, url: nil, full: false)
      claim = job.concurrency_claims.find { |job_claim| job_claim.label == label } if job.association(:concurrency_claims).loaded?
      state_name = claim&.state_name
      truncated_label = full ? label : truncate(label, length: 15)
      state_text = t(state_name, scope: "good_job.concurrency_claims.states") if state_name
      title = [(label if full || truncated_label != label), state_text].compact.join(" · ")

      options = { class: "badge font-monospace text-decoration-none #{'text-truncate mw-100 ' if full}#{CONCURRENCY_CLAIM_BADGE_CLASSES.fetch(state_name)}" }
      if title.present?
        options[:title] = title
        options[:data] = { bs_toggle: "tooltip" }
        # Make unlinked badges focusable so keyboard users can reveal the tooltip
        options[:tabindex] = 0 unless url
      end
      content = safe_join([
        (concurrency_claim_icon(state_name) if state_name),
        truncated_label,
        (tag.span(" (#{state_text})", class: "visually-hidden") if state_text),
      ].compact)
      url ? link_to(content, url, **options) : tag.span(content, **options)
    end

    # Renders the icon for a concurrency claim state.
    # @param state_name The name of the claim state.
    # @return The icon HTML.
    #: (Symbol state_name) -> ActiveSupport::SafeBuffer
    def concurrency_claim_icon(state_name)
      render_icon(CONCURRENCY_CLAIM_ICONS.fetch(state_name), class: "badge-icon me-1", aria: { hidden: true })
    end

    # The job states in which each job action is available.
    #: () -> Hash[Symbol, Array[String]]
    def job_action_states
      {
        reschedule: %w[scheduled retried queued],
        retry: %w[discarded],
        discard: %w[scheduled retried queued],
        force_discard: %w[running],
        destroy: %w[discarded succeeded],
      }
    end

    # Truncates long strings within a JSON-like structure for dashboard display.
    # @param value The value to truncate. Arrays and hashes are truncated recursively.
    # @param limit The maximum length of each string.
    # @return A copy of the value with long strings truncated.
    #: (untyped value, ?limit: Integer) -> untyped
    def truncate_display_value(value, limit: MAX_DISPLAY_STRING_LENGTH)
      case value
      when String
        value.length > limit ? "#{value.first(limit)}… [#{value.length} characters total]" : value
      when Array
        value.map { |element| truncate_display_value(element, limit: limit) }
      when Hash
        value.transform_values { |element| truncate_display_value(element, limit: limit) }
      else
        value
      end
    end

    # Formats a duration for display.
    # @param sec The duration in seconds.
    # @return The formatted duration, or +nil+ if there is no duration.
    #: (Numeric | ActiveSupport::Duration | String | nil sec) -> String?
    def format_duration(sec)
      return unless sec
      return "" if sec.is_a?(String) # pg interval support added in Rails 6.1

      if sec < 1
        t 'good_job.duration.milliseconds', ms: (sec * 1000).floor
      elsif sec < 10
        t 'good_job.duration.less_than_10_seconds', sec: number_with_delimiter(sec.floor(1))
      elsif sec < 60
        t 'good_job.duration.seconds', sec: sec.floor
      elsif sec < 3600
        t 'good_job.duration.minutes', min: (sec / 60).floor, sec: (sec % 60).floor
      else
        t 'good_job.duration.hours', hour: (sec / 3600).floor, min: ((sec % 3600) / 60).floor
      end
    end

    # Formats a chart bucket size in the largest unit that divides it evenly.
    # @param seconds The bucket size in seconds.
    #: (Integer seconds) -> String
    def format_performance_bucket_size(seconds)
      if seconds >= 365.days && (seconds % 365.days.to_i).zero?
        t "good_job.performance.range.bucket_size.years", count: seconds / 365.days.to_i
      elsif seconds >= 30.days && (seconds % 30.days.to_i).zero?
        t "good_job.performance.range.bucket_size.months", count: seconds / 30.days.to_i
      elsif seconds >= 1.day && (seconds % 1.day.to_i).zero?
        t "good_job.performance.range.bucket_size.days", count: seconds / 1.day.to_i
      elsif (seconds % 1.hour.to_i).zero?
        t "good_job.performance.range.bucket_size.hours", count: seconds / 1.hour.to_i
      elsif (seconds % 1.minute.to_i).zero?
        t "good_job.performance.range.bucket_size.minutes", count: seconds / 1.minute.to_i
      else
        t "good_job.performance.range.bucket_size.seconds", count: seconds
      end
    end

    # Renders a time element that shows how long ago or how far ahead a timestamp is.
    # @param timestamp The time to show.
    # @param options Options passed to +time_ago_in_words+.
    #: (ActiveSupport::TimeWithZone | Time timestamp, **untyped options) -> ActiveSupport::SafeBuffer
    def relative_time(timestamp, **options)
      options = options.reverse_merge({ scope: "good_job.datetime.distance_in_words" })
      text = t("good_job.helpers.relative_time.#{timestamp.future? ? 'future' : 'past'}", time: time_ago_in_words(timestamp, **options))
      tag.time(text, datetime: timestamp, title: timestamp)
    end

    # Formats a number with GoodJob's translated units.
    # @param count The number to format.
    #: (Numeric count) -> String?
    def number_to_human(count)
      super(count, **translate_hash("good_job.number.human.decimal_units"))
    end

    # Formats a number with GoodJob's translated delimiters.
    # @param count The number to format.
    #: (Numeric count) -> String?
    def number_with_delimiter(count)
      super(count, **translate_hash('good_job.number.format'))
    end

    # Looks up a translation that is a hash.
    # @param key The translation key.
    # @param options Options passed to the translation lookup.
    # @return The translation, or an empty hash if it does not exist.
    #: (String key, **untyped options) -> Hash[Symbol, untyped]
    def translate_hash(key, **options)
      translation_exists?(key, **options) ? translate(key, **options) : {}
    end

    # Whether a translation exists for the key.
    # @param key The translation key.
    # @param options Options passed to the translation lookup.
    #: (String key, **untyped options) -> bool
    def translation_exists?(key, **options)
      I18n.exists?(scope_key_by_partial(key), **options)
    end
  end
end
