# typed: true

# ActiveSupport::Duration passes these to its numeric value through method_missing,
# so the generated RBI doesn't declare them.
class ActiveSupport::Duration
  sig { params(other: T.any(Numeric, ActiveSupport::Duration)).returns(T::Boolean) }
  def <(other); end

  sig { params(ndigits: Integer).returns(Numeric) }
  def floor(ndigits = 0); end
end
