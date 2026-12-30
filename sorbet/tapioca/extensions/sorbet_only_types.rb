# typed: true
# frozen_string_literal: true

# Tapioca turns RBS comments into runtime signatures, so every type they name has
# to exist at runtime. Sorbet defines the type of ENV only statically.
# Tapioca loads this for `dsl`; prerequire.rb loads it for `gem`.
class Sorbet
  module Private
    module Static
      const_set(:ENVClass, ENV.singleton_class)
    end
  end
end
