# typed: true
# frozen_string_literal: true

module GoodJob
  # Base class for Dashboard charts.
  class BaseChart
    # Query binds for the chart's time range, which is the last day.
    # @return Binds for +start_time+ and +end_time+.
    #: -> Array[ActiveRecord::Relation::QueryAttribute]
    def start_end_binds
      end_time = Time.current
      start_time = end_time - 1.day

      [
        ActiveRecord::Relation::QueryAttribute.new('start_time', start_time, ActiveRecord::Type::DateTime.new),
        ActiveRecord::Relation::QueryAttribute.new('end_time', end_time, ActiveRecord::Type::DateTime.new),
      ]
    end

    # Builds a stable CSS color from a string, so that each string always gets the same color.
    # @param string Text to build the color from.
    # @return CSS +hsl()+ color.
    #: (String string) -> String
    def string_to_hsl(string)
      hash_value = string.sum

      hue = hash_value % 360
      saturation = (hash_value % 50) + 50
      lightness = '50'

      "hsl(#{hue}, #{saturation}%, #{lightness}%)"
    end
  end
end
