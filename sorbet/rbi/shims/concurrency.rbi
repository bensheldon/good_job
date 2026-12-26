# typed: true

# Class attributes that GoodJob::ActiveJobExtensions::Concurrency defines with
# `class_attribute` inside its `included` block.

module GoodJob::ActiveJobExtensions::Concurrency::ClassMethods
  sig { returns(T::Hash[Symbol, T.untyped]) }
  def good_job_concurrency_config; end

  sig { params(value: T::Hash[Symbol, T.untyped]).returns(T::Hash[Symbol, T.untyped]) }
  def good_job_concurrency_config=(value); end

  sig { returns(T::Array[GoodJob::ActiveJobExtensions::Concurrency::Rule]) }
  def good_job_concurrency_rules; end

  sig { params(value: T::Array[GoodJob::ActiveJobExtensions::Concurrency::Rule]).returns(T::Array[GoodJob::ActiveJobExtensions::Concurrency::Rule]) }
  def good_job_concurrency_rules=(value); end
end
