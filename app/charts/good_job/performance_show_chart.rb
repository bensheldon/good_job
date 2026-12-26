# typed: true
# frozen_string_literal: true

module GoodJob
  class PerformanceShowChart < BaseChart
    # These numbers are lifted from Sidekiq
    BUCKET_INTERVALS = [
      0.02, 0.03, 0.045, 0.065, 0.1,
      0.15, 0.225, 0.335, 0.5, 0.75,
      1.1, 1.7, 2.5, 3.8, 5.75,
      8.5, 13, 20, 30, 45,
      65, 100, 150, 225, 335,
      10**8 # About 3 years
    ].freeze

    # Create a new chart for a job class.
    # @param job_class The job class name.
    # @param range The time range to chart.
    # @param metric The latency metric to chart.
    #: (String job_class, ?GoodJob::PerformanceRange range, ?GoodJob::LatencyMetric::Base metric) -> void
    def initialize(job_class, range = GoodJob::PerformanceRange.new, metric = GoodJob::LatencyMetric.default)
      super()
      @job_class = job_class
      @range = range
      @metric = metric
    end

    # Chart.js configuration for a histogram of job latencies.
    #: -> Hash[Symbol, untyped]
    def data
      table_name = GoodJob::Execution.table_name

      interval_entries = BUCKET_INTERVALS.map { "interval '#{_1}'" }.join(",")
      bucket_expression = "WIDTH_BUCKET(#{@metric.expression}, ARRAY[#{interval_entries}])"
      sum_query = <<~SQL.squish
        SELECT
          #{bucket_expression} as bucket_index,
          COUNT(#{bucket_expression}) AS count
        FROM #{table_name} sources
        WHERE
          scheduled_at >= $1::timestamp
          AND scheduled_at < $2::timestamp
          AND job_class = $3
          AND #{@metric.presence_sql}
        GROUP BY bucket_index
      SQL

      binds = [
        *@range.start_end_binds,
        @job_class,
      ]
      labels = BUCKET_INTERVALS.map { |interval| GoodJob::ApplicationController.helpers.format_duration(interval) }
      labels[-1] = I18n.t("good_job.performance.show.slow")
      executions_data = GoodJob::Job.connection_pool.with_connection { |conn| conn.exec_query(GoodJob::Job.pg_or_jdbc_query(sum_query), "GoodJob Performance Job Chart", binds) }
      executions_data = executions_data.to_a.index_by { |data| data["bucket_index"] }

      bucket_data = 0.upto(BUCKET_INTERVALS.count).map do |bucket_index|
        executions_data.dig(bucket_index, "count") || 0
      end

      {
        type: "bar",
        data: {
          labels: labels,
          datasets: [{
            label: @job_class,
            data: bucket_data,
            backgroundColor: string_to_hsl(@job_class),
            borderColor: string_to_hsl(@job_class),
          }],
        },
        options: {
          plugins: {
            title: {
              display: true,
              text: @metric.histogram_title,
            },
          },
          scales: {
            y: {
              beginAtZero: true,
            },
          },
        },
      }
    end
  end
end
