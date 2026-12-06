# typed: true
# frozen_string_literal: true

module GoodJob
  module LatencyMetric
    # How long jobs took to run. Summed across a bucket because total execution time
    # is a measure of load.
    class Execution < Base
      EXPRESSION = "duration"

      # The metric's identifier.
      #: () -> Symbol
      def key = :execution

      # The SQL aggregate function used to combine values in a bucket.
      #: () -> String
      def aggregate = "SUM"

      # The SQL condition that selects rows with a value for this metric.
      #: () -> String
      def presence_sql = "duration IS NOT NULL"

      # The value charted for a bucket with no rows.
      #: () -> Integer
      def empty_value = 0

      # The default metric stays out of navigation URLs.
      #: () -> Hash[String, String]
      def to_params = {}

      # The title of the index chart.
      #: () -> String
      def chart_title = I18n.t("good_job.performance.index.chart_title")

      # The title of the histogram on the job class page.
      #: () -> String
      def histogram_title = I18n.t("good_job.performance.show.execution_chart_title")
    end
  end
end
