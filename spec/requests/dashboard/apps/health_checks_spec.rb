# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Dashboard::Apps::HealthChecks", type: :request do
  include Devise::Test::IntegrationHelpers

  let(:user) { users(:one) }
  let(:app_record) { create(:app_record, team: user.teams.first, status: :running) }

  def save(params) = patch dashboard_app_health_check_path(app_record), params: params

  def member(role)
    User.create!(email: "hc-#{role}@example.com", password: "password123456").tap do |u|
      TeamMembership.create!(user: u, team: app_record.team, role: role)
    end
  end

  it "sets a path, says when it applies, and offers a restart" do
    sign_in member(:member)
    save(health_check_mode: "path", health_check_path: "/up")
    expect(response).to redirect_to(dashboard_app_releases_path(app_record, anchor: "health-check"))
    expect(flash[:notice]).to eq("Health check saved. It takes effect on the next deploy or restart.")
    expect(app_record.reload).to have_attributes(health_check_mode: "path", health_check_path: "/up")
    follow_redirect!
    expect(response.body).to include("GET /up").and include("Restart now to apply")
  end

  it "turns the check off and clears the path" do
    app_record.update!(health_check_mode: "path", health_check_path: "/up")
    sign_in user
    save(health_check_mode: "off", health_check_path: "/up")
    expect(app_record.reload).to have_attributes(health_check_mode: "off", health_check_path: nil)
  end

  it "keeps the old setting and shows the reason for a bad path" do
    sign_in user
    save(health_check_mode: "path", health_check_path: "up")
    expect(flash[:alert]).to eq("Health check not saved: Health check path is invalid")
    expect(app_record.reload.health_check_mode).to eq("auto")
  end

  it "blocks a viewer" do
    sign_in member(:viewer)
    save(health_check_mode: "off")
    expect(response).not_to have_http_status(:success)
    expect(app_record.reload.health_check_mode).to eq("auto")
  end

  it "shows when the check was turned off automatically and why" do
    app_record.update!(health_check_mode: "off", health_check_fallback_at: Time.zone.local(2026, 12, 17, 9),
                       health_check_fallback_reason: "no answer on port 3000 (connection refused)")
    sign_in user
    get dashboard_app_releases_path(app_record)
    expect(response.body).to include("Turned off automatically on December 17, 2026: no answer on port 3000 (connection refused)")
    expect(response.body).not_to include("Restart now to apply")
  end
end
