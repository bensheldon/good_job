# typed: ignore -- uses rbs and rbs-inline, which have no RBIs in sorbet/rbi/gems
# frozen_string_literal: true

# Checks the RBS signature comments (`#: ...`) in lib/ and app/ while the specs run.
# Every call to a GoodJob method is checked against its signature, and a mismatch
# fails the example it happens in. A mismatch is recorded even when it happens on a
# background thread or inside GoodJob's own error handling, so it can't be swallowed.
#
# Turn it on with GOOD_JOB_TYPE_CHECK=1. It needs MRI Ruby 3.2 or later, because
# rbs-inline isn't installed on JRuby or older Rubies.
#
# Sorbet checks these signatures statically in bin/lint. This catches what Sorbet
# can't: values that come from untyped code, such as Rails or concurrent-ruby.
return if defined?(GoodJob::RbsTypeCheck)

module GoodJob
  module RbsTypeCheck
    TARGET_PREFIX = "GoodJob"

    # Types that exist only for Sorbet, mapped to what the value really is at runtime.
    SORBET_ONLY_TYPES = {
      "GoodJob::Job::PrivateRelation" => "::ActiveRecord::Relation",
      "Sorbet::Private::Static::ENVClass" => "untyped", # ENV is an instance of Object
    }.freeze

    # Spec doubles stand in for real objects, so they aren't checked.
    UNCHECKED_CLASSES = ["::RSpec::Mocks::TestDouble"].freeze

    # Methods that aren't checked, with the reason. Keep this list short.
    SKIPPED_METHODS = {
      # RBS wraps a method's block to check the block's calls. That changes the
      # block's arity, so ActiveSupport::Callbacks stops passing the job to it.
      ["lib/good_job/active_job_extensions/concurrency.rb", "set_callback"] => "wrapping the block breaks ActiveSupport callbacks",
    }.freeze

    ROOT = File.expand_path("../..", __dir__)

    Mismatch = Struct.new(:method_name, :message, :thread, :location)

    class << self
      def enabled?
        return false unless ENV["GOOD_JOB_TYPE_CHECK"].present? && ENV["GOOD_JOB_TYPE_CHECK"] != "0"
        raise "GOOD_JOB_TYPE_CHECK needs MRI Ruby 3.2 or later" if RUBY_ENGINE != "ruby" || RUBY_VERSION < "3.2"

        true
      end

      def mismatches
        @mutex.synchronize { @mismatches.dup }
      end

      def take_mismatches
        @mutex.synchronize { @mismatches.shift(@mismatches.size) }
      end

      def record(method_name, errors)
        message = errors.map { |error| RBS::Test::Errors.to_string(error) }.join("\n")
        location = caller_locations.find { |loc| loc.path.start_with?(ROOT) && loc.path.exclude?("/spec/support/") }
        @mutex.synchronize { @mismatches << Mismatch.new(method_name, message, Thread.current, location&.to_s) }
      end

      def install!
        require "rbs"
        require "rbs/test"
        require "rbs/inline"
        require "prism"

        @mutex = Mutex.new
        @mismatches = []

        Rails.application.eager_load!
        env = build_environment
        tester = RBS::Test::Tester.new(env: env)
        RBS::Test::Tester::MethodCallTester.prepend(RecordInsteadOfRaise)
        targets.each do |mod|
          next unless env.module_name?(RBS::TypeName.parse("::#{mod.name}"))

          tester.install!(mod, sample_size: 100, unchecked_classes: UNCHECKED_CLASSES)
        end
      end

      private

      def targets
        ObjectSpace.each_object(Module).select do |mod|
          name = Module.instance_method(:name).bind_call(mod)
          name && (name == TARGET_PREFIX || name.start_with?("#{TARGET_PREFIX}::"))
        end
      end

      # Converts the `#:` comments to RBS with rbs-inline, then declares any outside
      # type that the RBS core library doesn't know as an empty class or module.
      def build_environment
        sources = Dir[File.join(ROOT, "{lib,app}/**/*.rb")].reject { |path| path.include?("/templates/") }.sort.filter_map do |path|
          uses, decls, rbs_decls = RBS::Inline::Parser.parse(Prism.parse_file(path), opt_in: false)
          next unless decls

          rbs = RBS::Inline::Writer.write(uses, decls, rbs_decls)
          # rbs-inline reads an attribute's type only from a trailing comment, but our
          # attribute types are in a `#:` comment on the line above.
          rbs = rbs.gsub(/# : (.+)\n(\s*attr_(?:reader|writer|accessor) (?:self\.)?\w+\??): untyped/) { "# : #{::Regexp.last_match(1)}\n#{::Regexp.last_match(2)}: #{::Regexp.last_match(1)}" }
          # rbs-inline writes `attr_accessor` inside `class << self` as an instance attribute,
          # so an alias of it can't be resolved. Drop those aliases.
          rbs = rbs.gsub(/^\s*alias self\.(\S+) self\.(\S+)\n/) { |line| rbs.match?(/def self\.#{Regexp.escape(::Regexp.last_match(2))}\b|attr_\w+ self\.#{Regexp.escape(::Regexp.last_match(2))}\b/) ? line : "" }
          SKIPPED_METHODS.each_key do |file, method_name|
            rbs = rbs.gsub(/^\s*def (?:self\.)?#{Regexp.escape(method_name)}:.*\n(?:\s*\|.*\n)*/, "") if path.end_with?(file)
          end
          SORBET_ONLY_TYPES.each { |from, to| rbs = rbs.gsub(/(?<![\w:])(?:::)?#{Regexp.escape(from)}(?![\w:])/, to) }
          [path, rbs]
        end

        stubs = {}
        5.times do
          env = environment_with(sources, stubs)
          missing = missing_types(env)
          return env if missing.empty?

          missing.each do |name, (arity, mixin)|
            old_arity, old_mixin = stubs[name]
            stubs[name] = [[arity, old_arity || 0].max, mixin || old_mixin]
          end
        end
        raise "Couldn't resolve the types used in RBS comments: #{missing_types(environment_with(sources, stubs)).keys.join(', ')}"
      end

      def environment_with(sources, stubs)
        loader = RBS::EnvironmentLoader.new
        env = RBS::Environment.from_loader(loader)
        sources.each do |path, rbs|
          buffer = RBS::Buffer.new(name: Pathname(path), content: rbs)
          _, directives, decls = RBS::Parser.parse_signature(buffer)
          env.add_source(RBS::Source::RBS.new(buffer, directives, decls))
        end
        stub_rbs = stubs.map { |name, (arity, mixin)| stub_declaration(name, arity, mixin) }.join("\n")
        buffer = RBS::Buffer.new(name: Pathname("stubs.rbs"), content: stub_rbs)
        _, directives, decls = RBS::Parser.parse_signature(buffer)
        env.add_source(RBS::Source::RBS.new(buffer, directives, decls))
        env.resolve_type_names
      end

      def stub_declaration(name, arity, mixin)
        constant = name.delete_prefix("::").safe_constantize
        keyword = !mixin && (constant.is_a?(Class) || constant.nil?) ? "class" : "module"
        params = arity.positive? ? "[#{(1..arity).map { |i| "unchecked out T#{i}" }.join(', ')}]" : ""
        # Declare the enclosing namespaces too, or the stub's name can't be resolved.
        parents = name.delete_prefix("::").split("::")[0...-1]
        namespaces = parents.each_index.map { |i| parents[0..i].join("::") }
        namespaces.map { |ns| "#{ns.safe_constantize.is_a?(Class) ? 'class' : 'module'} ::#{ns}\nend\n" }.join +
          "#{keyword} ::#{name.delete_prefix('::')}#{params}\nend\n"
      end

      # Finds the outside types that the signatures use but the environment doesn't declare.
      def missing_types(env)
        builder = RBS::DefinitionBuilder.new(env: env)
        missing = {}
        env.class_decls.each_key do |type_name|
          next unless type_name.to_s.start_with?("::#{TARGET_PREFIX}")

          begin
            builder.build_instance(type_name).methods.each_value { |method| validate(env, method, missing) }
            builder.build_singleton(type_name).methods.each_value { |method| validate(env, method, missing) }
          rescue RBS::NoTypeFoundError, RBS::NoSuperclassFoundError => e
            missing[e.type_name.to_s] ||= [0, false]
          rescue RBS::NoMixinFoundError => e
            missing[e.type_name.to_s] = [0, true]
          rescue RBS::MixinClassError => e
            missing[e.member.name.to_s] = [0, true]
          end
        end
        missing
      end

      def validate(env, method, missing)
        method.defs.each do |defn|
          defn.type.each_type do |type|
            each_class_type(type) do |class_type|
              name = class_type.name
              next if env.type_name?(name)

              arity, mixin = missing[name.to_s]
              missing[name.to_s] = [[arity || 0, class_type.args.size].max, mixin || false]
            end
          end
        end
      end

      def each_class_type(type, &block)
        yield type if type.is_a?(RBS::Types::ClassInstance)
        type.each_type { |inner| each_class_type(inner, &block) } if type.respond_to?(:each_type)
      end
    end

    # Records a mismatch instead of raising it, so that GoodJob's own error handling
    # can't swallow it. The spec hooks below fail the run.
    module RecordInsteadOfRaise
      def call(_receiver, trace)
        method = definition.methods[trace.method_name]
        return unless method

        errors = check.overloaded_call(method, trace.method_name, trace, errors: [])
        RbsTypeCheck.record("#{self_class}#{format_method_name(trace.method_name)}", errors) unless errors.empty?
      end
    end
  end
end

if GoodJob::RbsTypeCheck.enabled?
  GoodJob::RbsTypeCheck.install!

  RSpec.configure do |config|
    config.after do
      mismatches = GoodJob::RbsTypeCheck.take_mismatches
      next if mismatches.empty?

      details = mismatches.uniq { |m| [m.method_name, m.message] }.map do |mismatch|
        thread = mismatch.thread == Thread.main ? "" : " (on thread #{mismatch.thread.name || mismatch.thread.object_id})"
        "#{mismatch.method_name}#{thread} at #{mismatch.location}:\n  #{mismatch.message}"
      end
      more = details.size > 10 ? "\n...and #{details.size - 10} more" : ""
      raise "A value didn't match its RBS signature comment:\n#{details.first(10).join("\n")}#{more}"
    end

    config.after(:suite) do
      leftover = GoodJob::RbsTypeCheck.take_mismatches
      raise "RBS signature mismatches after the last example:\n#{leftover.map { |m| "#{m.method_name}: #{m.message}" }.join("\n")}" if leftover.any?
    end
  end
end
