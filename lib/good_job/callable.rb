# typed: true
# frozen_string_literal: true

module GoodJob
  # An object that has case-equality to a Proc or Lambda by responding to #call.
  # This can be used to duck-type match in a case statement.
  module Callable
    # Whether the object responds to #call.
    # @param other The object to check.
    # @return Whether +other+ responds to +#call+.
    #: (untyped other) -> bool
    def self.===(other)
      other.respond_to?(:call)
    end
  end
end
