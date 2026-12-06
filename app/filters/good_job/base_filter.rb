# typed: true
# frozen_string_literal: true

module GoodJob
  class BaseFilter
    DEFAULT_LIMIT = 25
    EMPTY = '[none]'

    # @return Request parameters used to filter records.
    #: ActionController::Parameters
    attr_accessor :params

    # @return Query that all filters start from.
    #: ActiveRecord::Relation
    attr_accessor :base_query

    # @param params Request parameters used to filter records.
    # @param base_query Query that all filters start from. Defaults to {#default_base_query}.
    #: (ActionController::Parameters params, ?ActiveRecord::Relation? base_query) -> void
    def initialize(params, base_query = nil)
      @params = params
      @base_query = base_query || default_base_query
    end

    # Records for the current page, in display order.
    #: -> ActiveRecord::Relation
    def records
      @_records ||= begin
        after_id = params[:after_id]
        after_at = parse_after_at(params[:after_at])
        limit = params.fetch(:limit, DEFAULT_LIMIT)

        query_for_records.display_all(
          ordered_by: ordered_by,
          after_at: after_at,
          after_id: after_id
        ).limit(limit)
      end
    end

    # The last record on the current page.
    #: -> ActiveRecord::Base?
    def last
      @_last ||= records.last
    end

    # Record counts grouped by queue name.
    # @return Counts keyed by queue name.
    #: -> Hash[String?, Integer]
    def queues
      base_query.group(:queue_name).count
                .sort_by { |name, _count| name.presence || EMPTY }
                .to_h
    end

    # Record counts grouped by job class, for the selected queue.
    # @return Counts keyed by job class name.
    #: -> Hash[String?, Integer]
    def job_classes
      filtered_query(params.slice(:queue_name)).unscope(:select)
                                               .group(GoodJob::Job.params_job_class).count
                                               .sort_by { |name, _count| name.to_s }
                                               .to_h
    end

    # Record counts grouped by state.
    # @return Counts keyed by state name.
    # @raise NotImplementedError Subclasses must implement this method.
    #: -> Hash[String, Integer]
    def states
      raise NotImplementedError
    end

    # Names of the states that records can be filtered by.
    # @raise NotImplementedError Subclasses must implement this method.
    #: -> Array[String]
    def state_names
      raise NotImplementedError
    end

    # Filter parameters for building a URL, without blank values.
    # @param override Parameters to merge over the current ones.
    #: (?Hash[Symbol, untyped] override) -> Hash[Symbol, untyped]
    def to_params(override = {})
      {
        job_class: params[:job_class],
        label: params[:label],
        limit: params[:limit],
        queue_name: params[:queue_name],
        query: params[:query],
        state: params[:state],
        cron_key: params[:cron_key],
        finished_since: params[:finished_since],
      }.merge(override).delete_if { |_, v| v.blank? }
    end

    # Query with the filter parameters applied.
    # @param filtered_params Parameters to filter by.
    # @raise NotImplementedError Subclasses must implement this method.
    #: (?ActionController::Parameters filtered_params) -> ActiveRecord::Relation
    def filtered_query(filtered_params = params)
      raise NotImplementedError
    end

    # Number of records that match the filter.
    #: -> Integer
    def filtered_count
      filtered_query.count
    end

    # Column and direction that records are ordered by.
    #: -> [String, String]
    def ordered_by
      %w[created_at desc]
    end

    # Parameters for the next page of records.
    #: -> Hash[Symbol, untyped]
    def next_page_params
      order_column = ordered_by.first
      last_record = last

      {
        after_at: last_record&.send(order_column)&.iso8601(6),
        after_id: last_record&.id,
      }.merge(to_params)
    end

    private

    # Parses the +after_at+ pagination parameter.
    # @param value Raw parameter value.
    # @return The parsed time, or +nil+ if the value is missing or invalid.
    #: (untyped value) -> ActiveSupport::TimeWithZone?
    def parse_after_at(value)
      return unless value.is_a?(String) && value.present?

      Time.zone.parse(value)
    rescue ArgumentError
      nil
    end

    # Query used to load the records for display.
    # @raise NotImplementedError Subclasses must implement this method.
    #: -> untyped
    def query_for_records
      raise NotImplementedError
    end

    # Query to use when no base query is given.
    # @raise NotImplementedError Subclasses must implement this method.
    #: -> ActiveRecord::Relation
    def default_base_query
      raise NotImplementedError
    end
  end
end
