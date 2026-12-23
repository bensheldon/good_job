# typed: true
# frozen_string_literal: true

module GoodJob
  class BaseChart
    def start_end_binds
      end_time = Time.current
      start_time = end_time - 1.day

      [
        ActiveRecord::Relation::QueryAttribute.new('start_time', start_time, ActiveRecord::Type::DateTime.new),
        ActiveRecord::Relation::QueryAttribute.new('end_time', end_time, ActiveRecord::Type::DateTime.new),
      ]
    end

    MIN_HUE_GAP = 30

    # Each label starts from a hue hashed from its name, so it keeps its color
    # across pages. A label whose hue is too close to one already placed moves
    # to the nearest free hue, in hash order, so the result stays deterministic.
    def with_series_colors(datasets)
      labels = datasets.pluck(:label)
      # Below 180 / n degrees, n - 1 placed hues cannot cover the whole circle.
      min_gap = [MIN_HUE_GAP, 180 / [labels.size, 1].max].min
      placed_hues = []
      colors = labels.sort_by { |label| [Zlib.crc32(label), label] }.to_h do |label|
        hash_value = Zlib.crc32(label)
        hue = nearest_free_hue(hash_value % 360, placed_hues, min_gap)
        placed_hues << hue
        saturation = ((hash_value >> 16) % 50) + 50
        [label, "hsl(#{hue}, #{saturation}%, 50%)"]
      end

      datasets.map do |dataset|
        color = colors.fetch(dataset[:label])
        dataset.merge(backgroundColor: color, borderColor: color)
      end
    end

    private

    def nearest_free_hue(hue, placed_hues, min_gap)
      (0..180).flat_map { |offset| [hue + offset, hue - offset] }.map { |candidate| candidate % 360 }.find do |candidate|
        placed_hues.all? do |placed_hue|
          distance = (candidate - placed_hue) % 360
          [distance, 360 - distance].min >= min_gap
        end
      end
    end
  end
end
