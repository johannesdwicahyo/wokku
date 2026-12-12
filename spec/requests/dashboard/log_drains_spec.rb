require "rails_helper"

RSpec.describe "Dashboard::LogDrains", type: :request do
  include Devise::Test::IntegrationHelpers

  let(:user) { users(:one) }
  let(:app_record) { app_records(:one) }

  before { allow(Logs::Destination).to receive(:public?) { |u| !u.include?("10.0.0.1") } }

  it "lets a member add a drain and see it listed with its last_error escaped" do
    sign_in user
    post "/dashboard/apps/#{app_record.id}/log_drains",
         params: { log_drain: { url: "https://logs.example.com/in", token: "s3cret" } }
    expect(response).to redirect_to("/dashboard/apps/#{app_record.id}/logs")
    app_record.log_drains.first.update!(last_error: "<b>bad</b>")

    get "/dashboard/apps/#{app_record.id}/logs"
    expect(response.body).to include("https://logs.example.com/…", "&lt;b&gt;bad&lt;/b&gt;")
    expect(response.body).not_to include("s3cret")
  end

  it "shows validation errors for a private destination" do
    sign_in user
    post "/dashboard/apps/#{app_record.id}/log_drains", params: { log_drain: { url: "https://10.0.0.1/x" } }
    expect(app_record.log_drains.count).to eq(0)
    expect(flash[:alert]).to include("public address")
  end

  it "removes a drain" do
    sign_in user
    d = create(:log_drain, app_record: app_record)
    expect { delete "/dashboard/apps/#{app_record.id}/log_drains/#{d.id}" }.to change(LogDrain, :count).by(-1)
  end

  it "shows a viewer the drain without its query-string secret" do
    viewer = User.create!(email: "drain-dash-viewer2@example.com", password: "password123456")
    TeamMembership.create!(user: viewer, team: app_record.team, role: :viewer)
    create(:log_drain, app_record: app_record, url: "https://logs.example.com/in?api_key=s3cretq")
    create(:log_drain, app_record: app_record, url: "https://collectors.example.com/receiver/v1/http/SUMOpathTok3n")
    sign_in viewer
    get "/dashboard/apps/#{app_record.id}/logs"
    expect(response.body).to include("https://logs.example.com/…", "https://collectors.example.com/…")
    expect(response.body).not_to include("s3cretq")
    expect(response.body).not_to include("SUMOpathTok3n")
  end

  it "blocks a viewer from creating" do
    viewer = User.create!(email: "drain-dash-viewer@example.com", password: "password123456")
    TeamMembership.create!(user: viewer, team: app_record.team, role: :viewer)
    sign_in viewer
    post "/dashboard/apps/#{app_record.id}/log_drains", params: { log_drain: { url: "https://logs.example.com/in" } }
    expect(app_record.log_drains.count).to eq(0)
    expect(response).to have_http_status(:found).or have_http_status(:forbidden)
  end
end
