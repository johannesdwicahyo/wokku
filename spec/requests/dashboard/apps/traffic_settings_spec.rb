# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Dashboard::Apps::TrafficSettings", type: :request do
  include Devise::Test::IntegrationHelpers

  let(:user) { users(:one) }
  let(:app_record) { create(:app_record, team: user.teams.first) }

  def toggle(value) = patch dashboard_app_traffic_settings_path(app_record), params: { traffic_alerts_enabled: value }

  it "lets a member turn traffic alerts off and on" do
    member = User.create!(email: "traffic-member@example.com", password: "password123456")
    TeamMembership.create!(user: member, team: app_record.team, role: :member)
    sign_in member
    toggle("0")
    expect(response).to redirect_to(dashboard_app_monitor_path(app_record))
    expect(flash[:notice]).to eq("Traffic alerts turned off.")
    expect(app_record.reload.traffic_alerts_enabled).to be(false)
    toggle("1")
    expect(app_record.reload.traffic_alerts_enabled).to be(true)
  end

  it "blocks a viewer" do
    viewer = User.create!(email: "traffic-viewer@example.com", password: "password123456")
    TeamMembership.create!(user: viewer, team: app_record.team, role: :viewer)
    sign_in viewer
    toggle("0")
    expect(response).not_to have_http_status(:success)
    expect(app_record.reload.traffic_alerts_enabled).to be(true)
  end
end
