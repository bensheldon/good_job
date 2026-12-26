# typed: true
# frozen_string_literal: true

module GoodJob
  module LatencyMetric
    # How long jobs waited between becoming eligible and actually starting, the same
    # quantity as GoodJob::Execution#queue_latency. Averaged across a bucket because a
    # summed wait would grow with volume alone.
    class Queue < Base
      EXPRESSION = "(created_at - scheduled_at)"

      # The metric's identifier.
      #: () -> Symbol
      def key = :queue

      # The SQL aggregate function used to combine values in a bucket.
      #: () -> String
      def aggregate = "AVG"

      # The SQL condition that selects rows with a value for this metric.
      #: () -> String
      def presence_sql = "scheduled_at IS NOT NULL"

      # The title of the index chart.
      #: () -> String
      def chart_title = I18n.t("good_job.performance.index.chart_title_queue")

      # The title of the histogram on the job class page.
      #: () -> String
      def histogram_title = I18n.t("good_job.performance.show.queue_chart_title")
    end
  end
end
