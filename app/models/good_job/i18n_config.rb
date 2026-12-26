# typed: true
# frozen_string_literal: true

require "i18n"
require "set"

module GoodJob
  # I18n configuration used while the Dashboard renders.
  class I18nConfig < ::I18n::Config
    BACKEND = I18n::Backend::Simple.new
    AVAILABLE_LOCALES = GoodJob::Engine.root.join("config/locales").glob("*.yml").map { |path| File.basename(path, ".yml").to_sym }.uniq
    AVAILABLE_LOCALES_SET = AVAILABLE_LOCALES.inject(Set.new) { |set, locale| set << locale.to_s << locale.to_sym }

    # The I18n backend that loads GoodJob's locale files.
    #: -> I18n::Backend::Simple
    def backend
      BACKEND
    end

    # Locales that the Dashboard is translated into.
    #: -> Array[Symbol]
    def available_locales
      AVAILABLE_LOCALES
    end

    # Available locales as both strings and symbols.
    #: -> Set[String | Symbol]
    def available_locales_set
      AVAILABLE_LOCALES_SET
    end

    # The configured default locale for the Dashboard.
    #: -> (Symbol | String)
    def default_locale
      GoodJob.configuration.dashboard_default_locale
    end

    # I18n::Config stores these settings in class variables, which are shared with the
    # application's I18n config. Ignore writes made while the Dashboard is rendering
    # (e.g. a gem lazily running `I18n.available_locales |= [...]`) so they don't
    # replace the application's settings with the Dashboard's.
    # @param _locales Ignored.
    #: (untyped _locales) -> void
    def available_locales=(_locales)
    end

    # Ignore writes to the default locale for the same reason.
    # @param _locale Ignored.
    #: (untyped _locale) -> void
    def default_locale=(_locale)
    end
  end
end
