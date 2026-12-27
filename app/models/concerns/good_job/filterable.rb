# typed: true
# frozen_string_literal: true

module GoodJob
  # Shared methods for filtering Execution/Job records from the +good_jobs+ table.
  # @requires_ancestor: ActiveRecord::Base
  module Filterable
    extend ActiveSupport::Concern

    # Bounds every document fed to to_tsvector() so the combined tsvector stays
    # under PG's ~1 MB limit (PG::ProgramLimitExceeded: "string is too long for
    # tsvector"). Free-form columns (arguments, error, labels) are truncated, and
    # arguments are excluded from the full serialized_params document since they
    # are covered by their own truncated term.
    MAX_SEARCH_COLUMN_CHARS = 262_144

    # The string values of the non-argument params, which is what to_tsvector(jsonb) indexes.
    # Used to truncate oversized params without also indexing their keys and numbers, which
    # would change what matches and add lexemes. jsonb_path_query() would be shorter but needs
    # Postgres 12.
    NON_ARGUMENT_PARAMS_STRING_VALUES = <<~SQL.squish
      (
        WITH RECURSIVE nodes(value) AS (
          SELECT serialized_params - 'arguments'
          UNION ALL
          SELECT child.value FROM nodes, LATERAL (
            SELECT value FROM jsonb_each(CASE WHEN jsonb_typeof(nodes.value) = 'object' THEN nodes.value END)
            UNION ALL
            SELECT value FROM jsonb_array_elements(CASE WHEN jsonb_typeof(nodes.value) = 'array' THEN nodes.value END)
          ) child
        )
        SELECT string_agg(jsonb_build_array(value)->>0, ' ') FROM nodes WHERE jsonb_typeof(value) = 'string'
      )
    SQL

    included do
      #: self as singleton(GoodJob::BaseRecord) & GoodJob::Filterable::ClassMethods
      # Get records in display order with optional keyset pagination.
      # @!method display_all(ordered_by: ["created_at", "desc"], after_at: nil, after_id: nil)
      # @!scope class
      # @param ordered_by [Array<String>]
      #   Order to display records, from Filter#ordered_by
      # @param after_id [Numeric, String, nil]
      #   Display records after this ID for keyset pagination
      # @return [ActiveRecord::Relation]
      scope :display_all, (lambda do |ordered_by: %w[created_at desc], after_at: nil, after_id: nil|
        order_column, order_direction = ordered_by
        query = self

        if after_id.present?
          op = order_direction == 'asc' ? Arel::Nodes::GreaterThan : Arel::Nodes::LessThan
          uuid_type = ActiveRecord::ConnectionAdapters::PostgreSQL::OID::Uuid

          cursor_subquery = unscoped.select(arel_table[order_column], arel_table[primary_key]).where(primary_key => after_id)

          # Fall back to after_at if the cursor record has been destroyed.
          # UNION ALL returns the exact DB row first; the fallback row is only used when the subquery is empty.
          # The resulting WHERE clause looks like:
          #   WHERE (created_at, id) < (
          #     SELECT _cursor.* FROM (
          #       SELECT created_at, id FROM good_jobs WHERE id = $after_id  -- exact from DB
          #       UNION ALL
          #       SELECT $after_at, $after_id                                -- fallback if destroyed
          #     ) AS _cursor LIMIT 1
          #   )
          fallback = Arel::SelectManager.new.tap do |m|
            m.project(bind_value(order_column, after_at, ActiveRecord::Type::DateTime),
                      bind_value(primary_key, after_id, uuid_type))
          end
          union = cursor_subquery.arel.union(:all, fallback)
          cursor_arel = Arel::SelectManager.new.tap do |m|
            m.from(Arel::Nodes::As.new(Arel::Nodes::Grouping.new([union]), Arel.sql("_cursor")))
            m.project(Arel.sql("_cursor.*"))
            m.take(1)
          end

          query = query.where(op.new(
                                Arel::Nodes::Grouping.new([arel_table[order_column], arel_table[primary_key]]),
                                Arel::Nodes::Grouping.new([cursor_arel])
                              ))
        end

        query.order Arel.sql("#{order_column} #{order_direction}, #{primary_key} #{order_direction}")
      end)

      # Search records by text query.
      # @!method search_text(query)
      # @!scope class
      # @param query [String]
      #   Search Query
      # @return [ActiveRecord::Relation]
      scope :search_text, (lambda do |query|
        query = query.to_s.strip
        next if query.blank?

        # TODO: turn this into proper bind parameters in Arel
        tsvector = <<~SQL.squish
          (
            to_tsvector('english', id::text) ||
            to_tsvector('english', COALESCE(active_job_id::text, '')) ||
            CASE WHEN char_length((serialized_params - 'arguments')::text) <= #{MAX_SEARCH_COLUMN_CHARS}
              THEN to_tsvector('english', serialized_params - 'arguments')
              ELSE to_tsvector('english', COALESCE(LEFT(#{NON_ARGUMENT_PARAMS_STRING_VALUES}, #{MAX_SEARCH_COLUMN_CHARS}), ''))
            END ||
            to_tsvector('english', COALESCE(LEFT(serialized_params->>'arguments', #{MAX_SEARCH_COLUMN_CHARS}), '')) ||
            to_tsvector('english', COALESCE(LEFT(error, #{MAX_SEARCH_COLUMN_CHARS}), '')) ||
            to_tsvector('english', COALESCE(LEFT(array_to_string(labels, ' '), #{MAX_SEARCH_COLUMN_CHARS}), ''))
          )
        SQL
        to_tsquery_function = database_supports_websearch_to_tsquery? ? 'websearch_to_tsquery' : 'plainto_tsquery'
        # Full-text tokenization does not preserve identifier-like strings (URLs, globs of
        # numbers and letters), so also match the raw text columns as a substring.
        text_match = <<~SQL.squish
          (
            id::text ILIKE :like_pattern OR
            COALESCE(active_job_id::text, '') ILIKE :like_pattern OR
            serialized_params::text ILIKE :like_pattern OR
            COALESCE(error, '') ILIKE :like_pattern OR
            COALESCE(array_to_string(labels, ' '), '') ILIKE :like_pattern
          )
        SQL
        where("#{tsvector} @@ #{to_tsquery_function}('english', CAST(:query AS text)) OR #{text_match}", query: query, like_pattern: "%#{sanitize_sql_like(query)}%")
          .order(sanitize_sql_for_order([Arel.sql("ts_rank(#{tsvector}, #{to_tsquery_function}('english', CAST(? AS text)))"), query]) => 'DESC')
      end)
    end

    # @requires_ancestor: singleton(ActiveRecord::Base)
    module ClassMethods
      # Whether the database supports +websearch_to_tsquery+, which needs PostgreSQL 11 or later.
      # The result is cached for the class.
      #: -> bool
      def database_supports_websearch_to_tsquery?
        return @_database_supports_websearch_to_tsquery if defined?(@_database_supports_websearch_to_tsquery)

        @_database_supports_websearch_to_tsquery = connection_pool.with_connection { |conn| conn.postgresql_version >= 110000 }
      end
    end
  end
end
