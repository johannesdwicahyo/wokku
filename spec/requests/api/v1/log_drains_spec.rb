require "rails_helper"

RSpec.describe "API v1 log drains", type: :request do
  let(:user) { users(:one) }
  let(:app_record) { app_records(:one) }
  let(:headers) { { "Authorization" => "Bearer #{api_v1_token_for(user)}" } }
  let(:base) { "/api/v1/apps/#{app_record.id}/log_drains" }

  before { allow(Logs::Destination).to receive(:public?) { |u| !u.include?("10.0.0.1") } }

  it "creates an https drain, infers kind, and never returns the token" do
    post base, params: { url: "https://logs.example.com/in", token: "s3cret" }, headers: headers
    expect(response).to have_http_status(:created)
    body = JSON.parse(response.body)
    expect(body).to include("kind" => "https", "url" => "https://logs.example.com/…", "enabled" => true)
    expect(body.keys).not_to include("token")
    expect(response.body).not_to include("s3cret")
  end

  it "infers syslog from the scheme" do
    post base, params: { url: "syslog+tls://logs.example.com:6514" }, headers: headers
    expect(JSON.parse(response.body)["kind"]).to eq("syslog")
  end

  it "lists drains with last_error, without token" do
    create(:log_drain, app_record: app_record, last_error: "boom")
    get base, headers: headers
    row = JSON.parse(response.body).first
    expect(row["last_error"]).to eq("boom")
    expect(row.keys).not_to include("token")
  end

  it "lists the display form of the URL, never its query secret" do
    create(:log_drain, app_record: app_record, url: "https://logs.example.com/in?api_key=s3cretq")
    create(:log_drain, app_record: app_record, url: "https://collectors.example.com/receiver/v1/http/SUMOpathTok3n")
    get base, headers: headers
    expect(JSON.parse(response.body).map { _1["url"] }).to eq([ "https://logs.example.com/…", "https://collectors.example.com/…" ])
    expect(response.body).not_to include("s3cretq")
    expect(response.body).not_to include("SUMOpathTok3n")
  end

  it "422s on a URL with credentials" do
    post base, params: { url: "https://u:p@logs.example.com/in" }, headers: headers
    expect(response).to have_http_status(:unprocessable_content)
  end

  it "422s on a non-public destination" do
    post base, params: { url: "https://10.0.0.1/x" }, headers: headers
    expect(response).to have_http_status(:unprocessable_content)
    expect(response.body).to include("public address")
  end

  it "allows a free-plan app (not gated)" do
    post base, params: { url: "https://logs.example.com/in" }, headers: headers
    expect(response).to have_http_status(:created)
  end

  it "destroys a drain" do
    d = create(:log_drain, app_record: app_record)
    expect { delete "#{base}/#{d.id}", headers: headers }.to change(LogDrain, :count).by(-1)
    expect(response).to have_http_status(:ok)
  end

  it "403s a viewer on create" do
    viewer = User.create!(email: "drain-api-viewer@example.com", password: "password123456")
    TeamMembership.create!(user: viewer, team: app_record.team, role: :viewer)
    post base, params: { url: "https://logs.example.com/in" },
         headers: { "Authorization" => "Bearer #{api_v1_token_for(viewer)}" }
    expect(response).to have_http_status(:forbidden)
  end
end
