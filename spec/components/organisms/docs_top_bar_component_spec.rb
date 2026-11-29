require "rails_helper"

RSpec.describe Organisms::DocsTopBarComponent, type: :component do
  # Devise defines user_signed_in? lazily (on first route load), so verify-
  # partial-doubles can't see it in an isolated run.
  def signed_in(value)
    without_partial_double_verification { allow(vc_test_controller).to receive(:user_signed_in?).and_return(value) }
  end

  before { signed_in(false) }

  it "marks the API tab current when active: :api" do
    render_inline(described_class.new(active: :api, locale: :en))
    expect(page).to have_css("nav a[aria-current='page']", text: "API reference")
    expect(page).to have_css("nav a[aria-current='page']", count: 2) # desktop tabs + phone row
  end

  it "renders brand, search with shortcuts, the EN/ID switch and Sign in" do
    render_inline(described_class.new(active: :guides, locale: :en))
    expect(page).to have_link(href: "/docs", text: "Docs")
    expect(page).to have_css("button[data-action~='docs-search#open'] kbd")
    expect(page).to have_button("EN")
    expect(page).to have_link("Sign in", href: "/users/sign_in")
  end

  it "localizes the empty-search message, keeping the query placeholder for the controller" do
    I18n.with_locale(:id) { render_inline(described_class.new(active: :guides, locale: :id)) }
    expect(page.find("[data-controller='docs-search']")["data-docs-search-empty-value"]).to eq('Tidak ada hasil untuk "%{query}"')
  end

  it "shows Dashboard when signed in" do
    signed_in(true)
    render_inline(described_class.new(active: :guides, locale: :en))
    expect(page).to have_link("Dashboard", href: "/dashboard")
  end

  it "renders a lg:hidden Menu button wired to the sidebar when menu: true" do
    render_inline(described_class.new(active: :guides, locale: :en, menu: true))
    btn = page.find("button[aria-controls='docs-sidebar']")
    expect(btn[:class]).to include("lg:hidden")
    expect(btn["aria-expanded"]).to eq("false")
    expect(btn["data-action"]).to eq("click->dropdown#toggle")
    expect(btn.text).to include("Menu")
  end

  it "has no Menu button by default" do
    render_inline(described_class.new(active: :api, locale: :en))
    expect(page).not_to have_css("[aria-controls='docs-sidebar']")
  end

  it "keeps ?lang= on the section tabs and hands it to search for result links" do
    with_request_url("/docs/apps/deploy?lang=id") { render_inline(described_class.new(active: :guides, locale: :id)) }
    expect(page).to have_css("nav a[href='/docs?lang=id']", count: 2)
    expect(page).to have_css("nav a[href='/docs/api?lang=id']", count: 2)
    expect(page.find("[data-controller='docs-search']")["data-docs-search-lang-value"]).to eq("id")
  end

  it "leaves tab links bare without ?lang= and ignores unsupported values" do
    with_request_url("/docs/apps/deploy?lang=fr") { render_inline(described_class.new(active: :guides, locale: :en)) }
    expect(page).to have_css("nav a[href='/docs']", count: 2)
    expect(page.find("[data-controller='docs-search']")["data-docs-search-lang-value"]).to eq("")
  end
end
