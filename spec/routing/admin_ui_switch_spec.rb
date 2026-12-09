require "rails_helper"

RSpec.describe "admin_ui switch" do
  def with_admin_ui(value)
    Wokku.config.admin_ui = value
    Rails.application.reload_routes!
    yield
  ensure
    Wokku.config.admin_ui = nil
    Rails.application.reload_routes!
  end

  def named?(name) = Rails.application.routes.named_routes.key?(name)

  it "draws /admin by default" do
    expect(Wokku.config.admin_ui).to be(true)
    with_admin_ui(nil) { expect(named?(:admin_users)).to be(true) }
  end

  it "does not draw /admin when false, but keeps dashboard and the /servers redirect" do
    with_admin_ui(false) do
      expect(named?(:admin_users)).to be(false)
      expect(named?(:dashboard_apps)).to be(true)
      expect(Rails.application.routes.routes.map { _1.path.spec.to_s }).to include("/servers(.:format)")
    end
  end
end
