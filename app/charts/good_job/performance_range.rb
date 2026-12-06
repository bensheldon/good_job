# typed: true
# frozen_string_literal: true

module GoodJob
  class PerformanceRange
    PARAMETER_KEYS = %w[chart_range chart_start chart_end].freeze
    TIME_ZONE_PARAMETER_KEY = "chart_time_zone"
    INPUT_PARAMETER_KEYS = [*PARAMETER_KEYS, TIME_ZONE_PARAMETER_KEY].freeze
    DEFAULT_KEY = "24h"
    MAXIMUM_TIME_SERIES_COORDINATES = 30
    MAXIMUM_TIME_ZONE_LENGTH = 255
    # Restrict custom bounds to portable four-digit years in the timezone used by the page.
    MINIMUM_YEAR = 1000
    MAXIMUM_YEAR = 9999
    MINIMUM_LOCAL_VALUE = "1000-01-01T00:00:00"
    MAXIMUM_LOCAL_VALUE = "9999-12-31T23:59:59"
    TIMESTAMP_PATTERN = /\A\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d+)?(?:Z|[+-]\d{2}:\d{2})\z/
    LOCAL_TIMESTAMP_PATTERN = /\A(\d{4})-(\d{2})-(\d{2})T(\d{2}):(\d{2})(?::(\d{2}))?\z/

    OPTIONS = {
      "1h" => {
        label: "1h",
        duration: 1.hour,
        interval_seconds: 5.minutes.to_i,
        label_format: "%H:%M",
        label_style: "time",
      },
      "6h" => {
        label: "6h",
        duration: 6.hours,
        interval_seconds: 15.minutes.to_i,
        label_format: "%H:%M",
        label_style: "time",
      },
      "24h" => {
        label: "24h",
        duration: 24.hours,
        interval_seconds: 1.hour.to_i,
        label_format: "%H:%M",
        label_style: "time",
      },
      "7d" => {
        label: "7d",
        duration: 24.hours * 7,
        interval_seconds: 6.hours.to_i,
        label_format: "%b %-d %H:%M",
        label_style: "date_time",
      },
    }.freeze

    # All candidates become integer seconds. The 30-day and 365-day scales are fixed elapsed
    # durations for readable long-range charts, not calendar month or year aggregation.
    SEMANTIC_INTERVALS = [
      *[1, 2, 5, 10, 15, 30].map(&:seconds),
      *[1, 2, 5, 10, 15, 30].map(&:minutes),
      *[1, 2, 3, 6, 12].map(&:hours),
      *[1, 2, 3, 5, 7, 14].map(&:days),
      *[1, 2, 3, 6].map { |multiple| multiple * 30.days },
      *[1, 2, 5, 10, 20, 50, 100, 200, 500].map { |multiple| multiple * 365.days },
    ].map(&:to_i).uniq.sort.freeze

    attr_reader :end_time, :interval_seconds, :key, :label_format, :label_style, :start_time

    # Resolve a chart time range from request parameters.
    # @param params Request parameters. Defaults to +parameter_keywords+.
    # @param query_string The raw query string, used to detect repeated parameters.
    # @param parameter_keywords Parameters given as keywords when +params+ is +nil+.
    #: (?(ActionController::Parameters | Hash[untyped, untyped])? params, ?query_string: String?, **untyped parameter_keywords) -> void
    def initialize(params = nil, query_string: nil, **parameter_keywords)
      @params = params || parameter_keywords
      @repeated_parameter_keys = repeated_parameter_keys(query_string)
      @local_time_zone = local_time_zone
      resolve
    end

    # Limit a relation to executions scheduled within the range.
    # @param relation A model class or relation with a +scheduled_at+ column.
    # @return The filtered relation.
    #: (singleton(ActiveRecord::Base) | ActiveRecord::Relation relation) -> ActiveRecord::Relation
    def apply(relation)
      relation.where(scheduled_at: start_time...end_time)
    end

    # @param query_parameters The request query parameters.
    # @return Whether the query parameters already match the canonical parameters.
    #: (Hash[String, untyped] query_parameters) -> bool
    def canonical_parameters?(query_parameters)
      query_parameters.slice(*INPUT_PARAMETER_KEYS) == to_params
    end

    # Format a timestamp as a chart label.
    # @param timestamp The timestamp to format.
    #: (Time | ActiveSupport::TimeWithZone timestamp) -> String
    def chart_timestamp_label(timestamp)
      timestamp.in_time_zone.strftime(label_format)
    end

    # Format timestamps as chart labels.
    # Labels that repeat with different UTC offsets get the offset appended.
    # @param timestamps The timestamps to format.
    #: (Array[Time | ActiveSupport::TimeWithZone] timestamps) -> Array[String]
    def chart_timestamp_labels(timestamps)
      labels = timestamps.map { |timestamp| chart_timestamp_label(timestamp) }

      labels.each_index.group_by { |index| labels[index] }.each_value do |indices|
        next unless indices.many?

        offsets = indices.map { |index| timestamps.fetch(index).in_time_zone.formatted_offset }
        next unless offsets.uniq.many?

        indices.zip(offsets).each do |index, offset|
          labels[index] = "#{labels[index]} #{offset}"
        end
      end

      labels
    end

    # Format a timestamp as ISO 8601 for URL parameters.
    # @param timestamp The timestamp to format.
    #: (Time | ActiveSupport::TimeWithZone timestamp) -> String
    def canonical_timestamp(timestamp)
      timestamp = timestamp.in_time_zone
      # ISO 8601 cannot preserve the sub-minute historical offsets present in some IANA zones.
      timestamp.utc_offset.remainder(60).zero? ? timestamp.iso8601 : timestamp.utc.iso8601
    end

    # @return Whether the range uses custom bounds instead of a preset.
    #: -> bool
    def custom?
      key.nil?
    end

    # URL parameters for the custom start and end times.
    #: -> Hash[String, String]
    def custom_params
      {
        "chart_start" => canonical_timestamp(start_time),
        "chart_end" => canonical_timestamp(end_time),
      }
    end

    # @return Whether the range is the default range.
    #: -> bool
    def default?
      to_params.empty?
    end

    # Display label for the end time.
    #: -> String
    def end_label
      range_label(end_time)
    end

    # End time formatted for a +datetime-local+ input.
    #: -> String
    def end_local_value
      local_value(end_time)
    end

    # URL parameters for links that move to another page with this same range.
    #: -> Hash[String, String]
    def navigation_params
      return to_params unless key

      # A preset is a relative definition; navigation also carries this evaluated instance.
      {
        "chart_range" => key,
        "chart_start" => canonical_timestamp(start_time),
        "chart_end" => canonical_timestamp(end_time),
      }
    end

    # The preset ranges to offer in the range picker.
    #: -> Array[Hash[Symbol, String]]
    def options
      OPTIONS.map { |option_key, option| { key: option_key, label: option.fetch(:label) } }
    end

    # URL parameters for reloading the page with a fresh preset range.
    #: -> Hash[String, String]
    def reload_params
      return to_params if custom? || default?

      { "chart_range" => key }
    end

    # Query binds for the start and end times.
    #: -> Array[ActiveRecord::Relation::QueryAttribute]
    def start_end_binds
      [
        query_attribute("start_time", start_time, ActiveRecord::Type::DateTime.new),
        query_attribute("end_time", end_time, ActiveRecord::Type::DateTime.new),
      ]
    end

    # Display label for the start time.
    #: -> String
    def start_label
      range_label(start_time)
    end

    # Start time formatted for a +datetime-local+ input.
    #: -> String
    def start_local_value
      local_value(start_time)
    end

    # Query binds for the time series start, end and interval.
    # Keep this order in sync with the $1/$2/$3 placeholders in PerformanceIndexChart.
    #: -> Array[ActiveRecord::Relation::QueryAttribute]
    def time_series_binds
      [
        query_attribute("series_start_time", series_start_time, ActiveRecord::Type::DateTime.new),
        query_attribute("series_end_time", series_end_time, ActiveRecord::Type::DateTime.new),
        query_attribute("interval_seconds", interval_seconds, ActiveRecord::Type::Integer.new(limit: 8)),
      ]
    end

    # SQL that rounds a timestamp column down to the start of its time series bucket.
    # @param column_name The timestamp column.
    # @param start_expression SQL for the series start time.
    # @param interval_expression SQL for the bucket size in seconds.
    #: (String | Symbol column_name, start_expression: String, interval_expression: String) -> String
    def time_series_bucket_sql(column_name, start_expression:, interval_expression:)
      column_sql = GoodJob::Job.adapter_class.quote_column_name(column_name)

      <<~SQL.squish
        #{start_expression} +
        FLOOR(EXTRACT(EPOCH FROM (#{column_sql} - #{start_expression})) / #{interval_expression}) *
        #{interval_expression} * INTERVAL '1 second'
      SQL
    end

    # Number of buckets in the time series.
    #: -> Integer
    def time_series_coordinate_count
      coordinate_count(interval_seconds)
    end

    # Canonical URL parameters for the range.
    #: -> Hash[String, String]
    def to_params
      @canonical_params.dup
    end

    private

    # Round a time down to the start of its interval, in UTC.
    # @param time The time to round.
    # @param interval The interval in seconds.
    #: (ActiveSupport::TimeWithZone time, ?Integer interval) -> ActiveSupport::TimeWithZone
    def align_time(time, interval = interval_seconds)
      # JRuby can misreport rational epochs for extreme years even when integer seconds are correct.
      (time - (time.to_i % interval) - time.to_time.subsec).utc
    end

    # Round a time down to the start of its interval, as epoch seconds.
    # @param time The time to round.
    # @param interval The interval in seconds.
    #: (ActiveSupport::TimeWithZone time, Integer interval) -> Integer
    def aligned_epoch_seconds(time, interval)
      time.to_i.div(interval) * interval
    end

    # Number of buckets in the range for an interval.
    # @param interval The interval in seconds.
    #: (Integer interval) -> Integer
    def coordinate_count(interval)
      first_coordinate = aligned_epoch_seconds(start_time, interval)
      last_coordinate = aligned_epoch_seconds(end_time - Rational(1, 1_000_000), interval)

      ((last_coordinate - first_coordinate) / interval) + 1
    end

    # Parse custom start and end times from the parameters.
    # @return The start and end times, or +nil+ if either is missing or invalid.
    #: -> [ActiveSupport::TimeWithZone, ActiveSupport::TimeWithZone]?
    def custom_times
      parsed_start = parse_time("chart_start", @params[:chart_start])
      parsed_end = parse_time("chart_end", @params[:chart_end])
      return unless parsed_start && parsed_end && parsed_start < parsed_end

      [parsed_start, parsed_end]
    end

    # The smallest interval that keeps the series within the coordinate limit.
    #: -> Integer
    def custom_interval_seconds
      # Fall back to the coarsest interval rather than raising: MINIMUM_YEAR/MAXIMUM_YEAR bound the
      # widest possible range today, but nothing enforces that bound against SEMANTIC_INTERVALS.last.
      SEMANTIC_INTERVALS.find do |interval|
        coordinate_count(interval) <= MAXIMUM_TIME_SERIES_COORDINATES
      end || SEMANTIC_INTERVALS.last
    end

    # Label format and style for a custom range.
    #: -> Hash[Symbol, String]
    def custom_label_options
      elapsed_seconds = end_time - start_time

      if elapsed_seconds >= 365.days
        { label_format: "%b %-d, %Y %H:%M", label_style: "date_time_year" }
      elsif elapsed_seconds >= 24.hours
        { label_format: "%b %-d %H:%M", label_style: "date_time" }
      elsif interval_seconds < 1.minute
        { label_format: "%H:%M:%S", label_style: "time_seconds" }
      else
        { label_format: "%H:%M", label_style: "time" }
      end
    end

    # Parse a timestamp parameter.
    # @param parameter_key The parameter name.
    # @param value The parameter value.
    # @return The parsed time, or +nil+ if the value is invalid.
    #: (String parameter_key, untyped value) -> ActiveSupport::TimeWithZone?
    def parse_time(parameter_key, value)
      return if @repeated_parameter_keys.include?(parameter_key)
      return unless value.is_a?(String)

      timestamp = if TIMESTAMP_PATTERN.match?(value)
                    Time.iso8601(value)
                  elsif (local_match = LOCAL_TIMESTAMP_PATTERN.match(value))
                    parse_local_time(parameter_key, local_match)
                  end
      return unless timestamp
      return unless timestamp.to_f.finite?

      timestamp = timestamp.in_time_zone.change(usec: 0)
      return unless timestamp.year.between?(MINIMUM_YEAR, MAXIMUM_YEAR)

      timestamp
    rescue ArgumentError, RangeError
      nil
    end

    # Find range parameters that appear more than once in the query string.
    # @param query_string The raw query string.
    #: (String? query_string) -> Array[String]
    def repeated_parameter_keys(query_string)
      return [] if query_string.blank?

      keys = URI.decode_www_form(query_string).filter_map do |key, _value|
        key if INPUT_PARAMETER_KEYS.include?(key)
      end
      keys.tally.select { |_key, count| count > 1 }.keys
    rescue ArgumentError
      INPUT_PARAMETER_KEYS
    end

    # Build a query bind.
    # @param name The bind name.
    # @param value The bind value.
    # @param type The bind type.
    #: (String name, untyped value, ActiveModel::Type::Value type) -> ActiveRecord::Relation::QueryAttribute
    def query_attribute(name, value, type)
      ActiveRecord::Relation::QueryAttribute.new(name, value, type)
    end

    # Format a time for a +datetime-local+ input.
    # @param time The time to format.
    #: (ActiveSupport::TimeWithZone time) -> String
    def local_value(time)
      time.in_time_zone.strftime("%Y-%m-%dT%H:%M:%S")
    end

    # Parse a local timestamp in the requested time zone.
    # @param parameter_key The parameter name. An ambiguous end time resolves to the later instant.
    # @param match The match from +LOCAL_TIMESTAMP_PATTERN+.
    # @return The parsed time, or +nil+ if the local time does not exist.
    #: (String parameter_key, MatchData match) -> ActiveSupport::TimeWithZone?
    def parse_local_time(parameter_key, match)
      return unless @local_time_zone

      year = Integer(match[1], 10)
      month = Integer(match[2], 10)
      day = Integer(match[3], 10)
      hour = Integer(match[4], 10)
      minute = Integer(match[5], 10)
      second = Integer(match[6] || "0", 10)
      local_time = Time.utc(year, month, day, hour, minute, second)
      normalized_value = format("%04d-%02d-%02dT%02d:%02d:%02d", year, month, day, hour, minute, second)
      return unless local_time.strftime("%Y-%m-%dT%H:%M:%S") == normalized_value

      periods = @local_time_zone.tzinfo.periods_for_local(local_time)
      return if periods.empty?

      # A local input cannot carry an offset. Include both repeated fall-back occurrences
      # by resolving starts to the earlier instant and ends to the later instant.
      instants = periods.map do |period|
        local_time.ago(period.utc_total_offset).in_time_zone
      end
      parameter_key == "chart_end" ? instants.max : instants.min
    end

    # The time zone requested in the parameters.
    # @return The requested time zone, +Time.zone+ if none was given, or +nil+ if it is invalid.
    #: -> ActiveSupport::TimeZone?
    def local_time_zone
      return if @repeated_parameter_keys.include?(TIME_ZONE_PARAMETER_KEY)

      value = @params[TIME_ZONE_PARAMETER_KEY] || @params[TIME_ZONE_PARAMETER_KEY.to_sym]
      return Time.zone if value.nil?
      return unless value.is_a?(String) && value.bytesize <= MAXIMUM_TIME_ZONE_LENGTH
      return unless /\A[A-Za-z0-9._+-]+(?:\/[A-Za-z0-9._+-]+)*\z/.match?(value)

      tzinfo = TZInfo::Timezone.get(value)
      ActiveSupport::TimeZone.create(value, nil, tzinfo)
    rescue TZInfo::InvalidTimezoneIdentifier
      nil
    end

    # Display label for a range bound.
    # @param time The time to format.
    #: (ActiveSupport::TimeWithZone time) -> String
    def range_label(time)
      local_time = time.in_time_zone
      format = label_style == "date_time_year" ? "%b %-d, %Y %H:%M:%S" : "%b %-d, %H:%M:%S"
      label = local_time.strftime(format)

      backward_clock_transition? ? "#{label} #{local_time.formatted_offset}" : label
    end

    # Intentionally checks Time.zone (the server-rendered zone), not @local_time_zone: this backs
    # the initial server-rendered label, before any browser-zone enhancement. The client mirrors
    # this same concept for its own currently-displayed zone in
    # performance_range_controller.js#crossesBackwardClockTransition — keep both in sync in spirit
    # (elapsed exact time vs. elapsed civil time) but each must use its own zone, not the other's.
    # @return Whether the UTC offset at the end is smaller than at the start.
    #: -> bool
    def backward_clock_transition?
      @_backward_clock_transition ||= end_time.in_time_zone.utc_offset < start_time.in_time_zone.utc_offset
    end

    # Resolve the range bounds, interval and label format from the parameters.
    #: -> void
    def resolve
      range_key = preset_key

      if (times = custom_times)
        @start_time, @end_time = times

        # Do not attach a preset identity to tampered bounds with a different elapsed duration.
        if range_key && end_time - start_time == OPTIONS.fetch(range_key).fetch(:duration)
          @key = range_key
          @canonical_params = navigation_params
          options = OPTIONS.fetch(key)
        else
          @key = nil
          @canonical_params = custom_params
          @interval_seconds = custom_interval_seconds
          options = custom_label_options
        end
      else
        @key = range_key || DEFAULT_KEY
        options = OPTIONS.fetch(key)
        @end_time = current_end_time
        @start_time = end_time - options.fetch(:duration)
        @canonical_params = range_key ? { "chart_range" => key } : {}
      end

      @interval_seconds ||= options.fetch(:interval_seconds)
      @label_format = options.fetch(:label_format)
      @label_style = options.fetch(:label_style)
    end

    # The requested preset key, or +nil+ if it is missing or invalid.
    #: -> String?
    def preset_key
      return if @repeated_parameter_keys.include?("chart_range")

      value = @params[:chart_range]
      value if value.is_a?(String) && OPTIONS.key?(value)
    end

    # Start of the last time series bucket.
    #: -> ActiveSupport::TimeWithZone
    def series_end_time
      align_time(end_time - Rational(1, 1_000_000))
    end

    # Start of the first time series bucket.
    #: -> ActiveSupport::TimeWithZone
    def series_start_time
      align_time(start_time)
    end

    # The current time, rounded up to the next second.
    #: -> (ActiveSupport::TimeWithZone | Time)
    def current_end_time
      current_time = Time.current
      current_time.usec.zero? ? current_time : current_time.ceil
    end
  end
end
