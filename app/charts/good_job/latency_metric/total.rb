# typed: true
# frozen_string_literal: true

module GoodJob
  module LatencyMetric
    # How long jobs took end to end: the wait before starting plus the run itself.
    # Averaged across a bucket for the same reason as Queue.
    class Total < Base
      # NULL while an execution is still running, so the aggregates skip it rather than count zero.
      EXPRESSION = "(#{GoodJob::LatencyMetric::Queue::EXPRESSION} + #{GoodJob::LatencyMetric::Execution::EXPRESSION})".freeze

      # Identifier for this metric.
      #: -> Symbol
      def key = :total

      # SQL aggregate function used to combine values in a bucket.
      #: -> String
      def aggregate = "AVG"

      # SQL condition that selects executions that have this metric.
      #: -> String
      def presence_sql = "scheduled_at IS NOT NULL AND duration IS NOT NULL"

      # Title for the chart on the performance index page.
      #: -> String
      def chart_title = I18n.t("good_job.performance.index.chart_title_total")

      # Title for the histogram on the performance detail page.
      #: -> String
      def histogram_title = I18n.t("good_job.performance.show.total_chart_title")
    end
  end
end
