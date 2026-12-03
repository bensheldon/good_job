# frozen_string_literal: true

require 'rails_helper'

RSpec.describe GoodJob::BaseChart do
  subject(:chart) { described_class.new }

  describe "#with_series_colors" do
    def hues(labels)
      datasets = chart.with_series_colors(labels.map { |label| { label: label } })
      datasets.to_h { |dataset| [dataset[:label], dataset[:borderColor][/\Ahsl\((\d+),/, 1].to_i] }
    end

    def min_hue_distance(hues)
      hues.values.combination(2).map do |a, b|
        distance = (a - b) % 360
        [distance, 360 - distance].min
      end.min
    end

    it "keeps series with similar names at least 30 degrees apart" do
      # CRC32 alone puts within_1_hour and within_5_minutes 2 degrees apart.
      labels = %w[within_1_hour within_10_seconds within_5_minutes within_1_minute monitoring]

      expect(min_hue_distance(hues(labels))).to be >= 30
    end

    it "gives a label the same color regardless of the order of the datasets" do
      labels = %w[within_1_hour within_10_seconds within_5_minutes within_1_minute monitoring]

      expect(hues(labels.reverse)).to eq(hues(labels))
    end

    it "keeps a label's hashed color when nothing clashes with it" do
      expect(hues(%w[low owl])).to eq(hues(%w[low]).merge(hues(%w[owl])))
    end

    it "gives every series a distinct color when there are more than 12 series" do
      labels = Array.new(40) { |index| "queue_#{index}" }

      expect(min_hue_distance(hues(labels))).to be >= 180 / 40
    end
  end
end
