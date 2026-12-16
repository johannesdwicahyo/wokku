require "rails_helper"

RSpec.describe "Dashboard::Apps::Monitor", type: :request do
  include Devise::Test::IntegrationHelpers

  let(:user) { users(:one) }
  let(:app_record) { app_records(:one) }

  before { sign_in user }

  describe "GET /dashboard/apps/:app_id/monitor" do
    it "renders the page with the empty-state banner when no buckets exist" do
      get dashboard_app_monitor_path(app_record)
      expect(response).to have_http_status(:ok)
      expect(response.body).to include("No request data yet")
    end

    it "renders stat tiles when aggregates exist" do
      RequestAggregate.create!(
        app_record: app_record,
        bucket_start: 10.minutes.ago,
        req_count: 120, p50_ms: 30, p95_ms: 180,
        error_4xx: 3, error_5xx: 1, bytes_sent_total: 50_000
      )
      get dashboard_app_monitor_path(app_record)
      expect(response).to have_http_status(:ok)
      # rpm = 120 / (24h*60min) ≈ 0.1 — just check the tile labels exist
      expect(response.body).to include("Req / minute")
      expect(response.body).to include("p95 latency")
      expect(response.body).to include("Error rate")
    end

    it "renders the slow-requests table when samples exist" do
      RequestSample.create!(
        server: app_record.server, app_record: app_record, ts: 5.minutes.ago,
        method: "GET", path: "/api/slow", status: 200, response_time_ms: 1500,
        bytes_sent: 500, remote_addr: "1.2.3.4"
      )
      get dashboard_app_monitor_path(app_record)
      expect(response.body).to include("/api/slow")
      expect(response.body).to include("1500ms")
    end
  end

  describe "traffic charts" do
    before do
      create(:request_aggregate, app_record: app_record, bucket_start: RequestAggregate.bucket_for(10.minutes.ago),
        req_count: 10, count_2xx: 8, error_5xx: 2, duration_buckets: [ 0, 0, 0, 10, 0, 0, 0, 0, 0, 0, 0, 0 ])
    end

    it "renders the three charts, range tabs and the alerts toggle" do
      get dashboard_app_monitor_path(app_record)
      page = Capybara.string(response.body)
      expect(page).to have_css("svg[data-chart=requests][role=img] title")
      expect(page).to have_css("svg[data-chart=errors_5xx][role=img] title")
      expect(page).to have_css("svg[data-chart=latency][role=img] title")
      expect(page).to have_link("7d", href: dashboard_app_monitor_path(app_record, range: "7d"))
      expect(page.text).to include("Traffic alerts: on")
      expect(page).to have_button("Turn off")
      expect(page).not_to have_css("[data-traffic-alert-banner]")
    end

    it "says sending is not enabled while the app's server has traffic alerts off" do
      app_record.server.update_columns(traffic_alerts_enabled: false)
      get dashboard_app_monitor_path(app_record)
      expect(Capybara.string(response.body).text).to include("Traffic alerts: on (sending not enabled on this server yet)")
      expect(Capybara.string(response.body)).to have_button("Turn off")
    end

    it "says plainly on when both the app and its server have traffic alerts on" do
      app_record.server.update_columns(traffic_alerts_enabled: true)
      get dashboard_app_monitor_path(app_record)
      text = Capybara.string(response.body).text
      expect(text).to include("Traffic alerts: on")
      expect(text).not_to include("sending not enabled")
    end

    it "shows the open-alert banner and shades the alert period" do
      create(:app_traffic_alert, app_record: app_record, kind: "slow", opened_at: 20.minutes.ago)
      get dashboard_app_monitor_path(app_record)
      page = Capybara.string(response.body)
      expect(page.find("[data-traffic-alert-banner]").text).to include("Slow responses")
      expect(page).to have_css("svg[data-chart=latency] rect[data-alert-period]")
    end

    it "marks deploys in range as vN" do
      d = create(:deploy, :succeeded, app_record: app_record, finished_at: 2.hours.ago)
      Release.create!(app_record: app_record, deploy: d, version: 7)
      get dashboard_app_monitor_path(app_record)
      expect(Capybara.string(response.body)).to have_css("svg[data-chart=requests] text", text: "v7")
    end

    it "shows turn on when alerts are off and hides the toggle from a viewer" do
      app_record.update!(traffic_alerts_enabled: false)
      get dashboard_app_monitor_path(app_record)
      expect(response.body).to include("Traffic alerts: off")
      expect(Capybara.string(response.body)).to have_button("Turn on")

      viewer = User.create!(email: "monitor-viewer@example.com", password: "password123456")
      TeamMembership.create!(user: viewer, team: app_record.team, role: :viewer)
      sign_in viewer
      get dashboard_app_monitor_path(app_record)
      expect(response).to have_http_status(:ok)
      expect(Capybara.string(response.body)).not_to have_button("Turn on")
    end

    it "shows hourly points for 7d" do
      get dashboard_app_monitor_path(app_record, range: "7d")
      expect(response.body).to include("last 7 days · hourly points")
      expect(bar_width).to be_within(0.01).of(960 * 3600.0 / 7.days)
    end

    def bar_width = Capybara.string(response.body).first("svg[data-chart=requests] rect")[:width].to_f

    it "draws 24h request bars one 5-minute step wide" do
      get dashboard_app_monitor_path(app_record)
      expect(bar_width).to be > 1
      expect(bar_width).to be_within(0.01).of(960 * 300.0 / 24.hours)
    end

    it "falls back to 24h for an unknown range" do
      get dashboard_app_monitor_path(app_record, range: "1y")
      expect(response).to have_http_status(:ok)
      expect(Capybara.string(response.body)).to have_css("a[aria-current=page]", text: "24h")
    end
  end

  describe "without authentication" do
    it "redirects to sign-in" do
      sign_out user
      get dashboard_app_monitor_path(app_record)
      expect(response).to redirect_to(new_user_session_path)
    end
  end
end
