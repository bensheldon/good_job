# typed: true
# frozen_string_literal: true

module GoodJob
  module LatencyMetric
    # A measurement the Performance charts can plot. Subclasses supply a SQL
    # expression over +good_job_executions+, the aggregate that summarizes it per
    # time bucket, and their titles.
    class Base
      # The SQL expression for the measurement.
      #: () -> String
      def expression = self.class.const_get(:EXPRESSION)

      # The SQL expression as an Arel node.
      #: () -> Arel::Nodes::SqlLiteral
      def to_arel = Arel.sql(expression)

      # The value to plot for an empty bucket.
      # +nil+ plots an empty bucket as a gap. A summed metric overrides this with a true zero.
      #: () -> Integer?
      def empty_value = nil

      # URL params that select this metric.
      #: () -> Hash[Symbol, String]
      def to_params = { PARAMETER_KEY => key.to_s }

      # Whether the chart draws a line across empty buckets.
      #: () -> bool
      def span_gaps? = empty_value.nil?
    end
  end
end
