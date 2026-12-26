# Contributing to GoodJob

<!-- Please keep this section in sync with README.md#contribute -->

All contributions, from feedback to code and beyond, are welcomed and appreciated 🙏

- Review the [Prioritized Project Backlog](https://github.com/bensheldon/good_job/projects/1).
- Open a new Issue or contribute to an [existing Issue](https://github.com/bensheldon/good_job/issues). Questions or suggestions are fantastic.
- Participate according to our [Code of Conduct](/CODE_OF_CONDUCT.md).
- Financially support the project via [Sponsorship](https://github.com/sponsors/bensheldon).

For gem development and debugging information, please review the [README's Gem Development section](/README.md#gem-development).

## Development Guidelines

- **Gem database migrations must be non-breaking if not applied.** Any new column added via a GoodJob update migration must function as a progressive enhancement: GoodJob must work correctly without it, and applying the migration only unlocks additional functionality. This keeps update migrations optional until the next major GoodJob release, so that applying them is never a breaking change.
  - Update the singular install migration template, then add a new numbered update migration. Migrations should be a no-op if the install migration already applied the change (`up` can be a no-op), but the update migration must be rollbackable (`down` must always be applicable).
  - In model or behavioral code, guard anything that requires the new column so that if the migration hasn't run, the code does not raise. Use `has_attribute?`, `column_names.include?`, or similar guards.
  - Update `GoodJob.migrated?` to check for the latest migration change. It only needs to check the last change because migrations are expected to run in order.
  - Add an entry to `spec/integration/breaking_migrations_spec.rb` to smoke-test that the new column is handled gracefully when absent.
  - Some Active Record features are difficult to make safe, e.g. `enum`, which raises at schema load time when the backing column does not exist.
- When converting dynamic configuration into a value, call the method `resolve_[property]`. For example, if the configuration takes a constantizable string or a callable proc that needs to, at some point, be evaluated into a usable value.
- **Log through `GoodJob::LogSubscriber`.** Don't call `GoodJob.logger` directly. Instrument an `ActiveSupport::Notifications` event named `[event].good_job` and add a matching `[event]` method to `GoodJob::LogSubscriber` that writes the log line.

## Other Errata

- **Active Record `attribute` cannot be used.** Calling `attribute` (the AR attributes API) necessitates a database connection when Tapioca runs its DSL compilers, which breaks Tapioca's type generation. Use explicit accessor methods instead.
- **Sorbet is used without `sorbet-runtime`.** Files in `lib/` and `app/` are `# typed: true`. Never add `sig`, `T.let`, `T.must` or other runtime type code to library files. Write types as [RBS comments](https://sorbet.org/docs/rbs-support) instead. They are plain comments, so nothing loads at runtime.
  - Every method has a signature in a `#:` comment directly above its `def`, for example `#: (String name, ?limit: Integer?) -> bool`. Put an attribute's type in a `#:` comment above its `attr_reader`, for example `#: Integer`. A long signature can continue on the next lines with `#|`.
  - If the signature has a block, the method must name it, for example `def capture(&block)`, even if the method only calls `yield`.
  - Don't put types in YARD tags. Write `@param name description` and `@return description`. `.yard_support.rb` copies the types from the signature into the docs, and `bin/lint` fails if a tag has its own type.
  - In an `ActiveSupport::Concern`, put `# @requires_ancestor: ActiveRecord::Base` above the module so that Sorbet knows which class includes it. Start each `included do` block with a comment that tells Sorbet what `self` is, for example `#: self as singleton(GoodJob::BaseRecord) & GoodJob::MyConcern::ClassMethods`. Use a plain `module ClassMethods` instead of `class_methods do`, and put `# @requires_ancestor: singleton(ActiveRecord::Base)` above it.
  - Some methods are generated at runtime, for example by `mattr_accessor`. Put their signatures in `sorbet/rbi/shims/good_job.rbi`.
  - Fix type errors by changing the code a little, without changing behavior. For example, copy a nilable attribute into a local variable before you check it for `nil`, or assign the result of a block instead of reassigning a variable inside it.
  - Regenerate DSL RBIs with `bin/tapioca_dsl`. It runs Tapioca against the demo app and keeps only the `GoodJob` RBIs.
  - Sorbet can't check a signature when the value comes from untyped code, such as Rails, a view or a hash. Run the specs with `GOOD_JOB_TYPE_CHECK=1` to check the signatures at runtime as well. A mismatch fails the example, even when it happens on a background thread. Spec doubles aren't checked. Pass real values, such as `ActionController::Parameters` instead of a Hash, rather than loosening a signature to fit a spec.
- **Use Timecop instead of Rails' time test helpers.** Rails'. When time traveling, Timecop allows time to advance whereas `travel_to` freezes the clock. Behavior under test may depend on time advancing (e.g. `wait_until` timeouts, scheduled tasks).
- **Run specs in parallel with `bin/parallel_rspec`.** Set up the per-process test databases once with `bundle exec rake parallel:create parallel:load_schema`. In a git worktree, test database names are suffixed with the worktree name (e.g. `good_job_test_myworktree2`) so concurrent worktrees do not collide. `bin/teardown` drops this checkout's test databases. Use `RUN_SERIALLY=1` to run the `parallel:*` database tasks one at a time.
