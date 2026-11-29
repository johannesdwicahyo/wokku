module Organisms
  # Docs top bar (guides + API reference): brand, section tabs, search,
  # EN/ID switch, Dashboard / Sign in. Changelog is a cloud route, so its
  # tab shows only when the host app defines `changelog_path`.
  class DocsTopBarComponent < ApplicationComponent
    def initialize(active:, locale:, menu: false)
      @active = active.to_sym
      @locale = locale.to_sym
      @menu = menu
    end
    attr_reader :locale, :menu

    def tabs
      list = [
        [ :guides, t("docs.top.guides"), "/docs" ],
        [ :api, t("docs.top.api"), "/docs/api" ],
        [ :cli, t("docs.top.cli"), "/docs/cli" ]
      ]
      list << [ :changelog, t("docs.top.changelog"), helpers.changelog_path ] if helpers.respond_to?(:changelog_path)
      list.map { |key, label, href| [ key, label, lang_param ? "#{href}?lang=#{lang_param}" : href ] }
    end

    # The page's own ?lang= (supported values only); tabs and search results
    # carry it so a reader who picked a language stays in it.
    def lang_param
      lang = helpers.params[:lang].to_s
      lang if DocsController::SUPPORTED_LOCALES.include?(lang)
    end

    def current?(key) = key == @active
    def tab_state(key) = current?(key) ? "text-ink border-live" : "text-muted border-transparent hover:text-ink"
    def signed_in? = helpers.user_signed_in?
  end
end
