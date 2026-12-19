# frozen_string_literal: true

require "rails_helper"

RSpec.describe AppRecord, "#health_check_fallback_eligible?" do
  let(:app) { app_records(:one) }

  before do
    app.update_columns(health_check_mode: "auto", health_check_passed_at: nil, health_check_fallback_at: nil)
    app.server.update_columns(auto_healthchecks_enabled: true)
  end

  it "is eligible on a host with checks on, never passed, never fallen back" do
    expect(app.reload).to be_health_check_fallback_eligible
  end

  it "is not eligible while the host's checks are off (nothing was ever checked)" do
    app.server.update_columns(auto_healthchecks_enabled: false)
    expect(app.reload).not_to be_health_check_fallback_eligible
  end
end
