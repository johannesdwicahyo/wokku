require "rails_helper"

RSpec.describe "API logs from blocks", type: :request do
  let(:user) { User.create!(email: "logs-blocks@example.com", password: "password123456") }
  let(:team) do
    Team.create!(name: "Logs Blocks Team", owner: user).tap { |t| TeamMembership.create!(user: user, team: t, role: :admin) }
  end
  let(:server) { Server.create!(name: "prod", host: "1.2.3.4", team: team) }
  let!(:app_record) { AppRecord.create!(name: "myapp", server: server, team: team, creator: user) }
  let(:headers) { { "Authorization" => "Bearer #{api_v1_token_for(user)}" } }
  let(:root) { Pathname.new(Dir.mktmpdir) }

  before { allow(Logs::Store).to receive(:root).and_return(root) }
  after { FileUtils.rm_rf(root) }

  def seed_block
    rel = "#{app_record.id}/x.ndjson.gz"
    FileUtils.mkdir_p(root.join(rel).dirname)
    Zlib::GzipWriter.open(root.join(rel).to_s) do |gz|
      gz.write(JSON.generate(t: 1.minute.ago.utc.iso8601(9), p: "web", c: "wokku-myapp-web.1", s: "stdout", l: "info", m: "block line") + "\n")
    end
    create(:log_block, app_record: app_record, server: server, started_at: 2.minutes.ago, ended_at: 30.seconds.ago, path: rel)
  end

  it "returns the same keys with the flag on as off" do
    Log.create!(server: server, app_record: app_record, container: "c", ts: 1.hour.ago, line: "row line", level: "info")
    get "/api/v1/apps/#{app_record.id}/logs", headers: headers
    off_keys = response.parsed_body["logs"].first.keys

    server.update_columns(wokkud_logs_enabled: true)
    seed_block
    get "/api/v1/apps/#{app_record.id}/logs", headers: headers
    row = response.parsed_body["logs"].first
    expect(row["line"]).to eq("block line")
    expect(row.keys).to eq(off_keys)
    expect(off_keys).to eq(%w[ts container level line])
  end

  it "adds truncated: true only when the search stopped early" do
    server.update_columns(wokkud_logs_enabled: true)
    seed_block
    get "/api/v1/apps/#{app_record.id}/logs", headers: headers
    expect(response.parsed_body).not_to have_key("truncated")

    stub_const("Logs::Store::SCAN_BUDGET_BYTES", 0)
    create(:log_block, app_record: app_record, server: server, started_at: 3.hours.ago, ended_at: 2.hours.ago,
                       path: "#{app_record.id}/missing.ndjson.gz")
    get "/api/v1/apps/#{app_record.id}/logs", headers: headers, params: { q: "block" }
    expect(response.parsed_body["truncated"]).to be(true)
    expect(response.parsed_body["source"]).to eq("durable")
  end

  it "documents truncated in the OpenAPI logs response" do
    spec = YAML.safe_load_file(Wokku.config.openapi_path, permitted_classes: [ Date, Time ])
    props = spec.dig("paths", "/api/v1/apps/{app_id}/logs", "get", "responses", "200", "content", "application/json", "schema", "properties")
    expect(props.dig("truncated", "type")).to eq("boolean")
  end
end
