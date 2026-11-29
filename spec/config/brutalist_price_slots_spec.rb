require "rails_helper"

# The starting price comes from the host app (cloud pricing), so the copy
# carries a %{from} slot instead of a hardcoded "Rp15K".
RSpec.describe "brutalist.yml price slots" do
  keys = %w[hero.body hero.pill_price compare.headline compare.rows.wokku.price cta.body
            footer.cols.solutions.links pricing_tiers.sub]

  %w[en id].each do |locale|
    it "has no hardcoded starting price in #{locale}" do
      raw = File.read(Wokku::Engine.root.join("config/locales/#{locale}/brutalist.yml"))
      expect(raw).not_to match(/15K|15rb|15\\.000|15,000/)
    end

    it "fills every #{locale} price slot from from:" do
      I18n.with_locale(locale) do
        keys.each do |key|
          value = Array(I18n.t(key, from: "RpX", deep_interpolation: true)).join(" ")
          expect(value).to include("RpX"), "#{locale}.#{key} has no %{from} slot"
          expect(value).not_to include("%{from}")
        end
      end
    end
  end
end
