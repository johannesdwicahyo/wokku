require "rails_helper"

RSpec.describe "API::V1::Logs::Ingest", type: :request do
  let(:server)     { servers(:one) }
  let(:app_record) { app_records(:one) }
  # NOTE: don't name this `let(:app)` — `app` is the Rack-app accessor
  # used by Rack::Test internally. Shadowing it makes Rack::Test try to
  # call `.call(env)` on an AppRecord, which fails with the world's
  # most confusing NoMethodError.
  let(:token)  { server.ingest_token }
  let(:headers) { { "Authorization" => "Bearer #{token}", "Content-Type" => "application/x-ndjson" } }

  describe "POST /api/v1/logs/ingest" do
    let(:ndjson) do
      [
        { ts: "2026-05-25T12:00:00Z", container: "#{app_record.name}.web.1", message: "GET / 200" },
        { ts: "2026-05-25T12:00:01Z", container: "#{app_record.name}.web.1", message: "ERROR connection refused" }
      ].map(&:to_json).join("\n")
    end

    it "ingests the batch and returns count" do
      expect {
        post "/api/v1/logs/ingest", params: ndjson, headers: headers
      }.to change { Log.count }.by(2)
      expect(response).to have_http_status(:ok)
      expect(JSON.parse(response.body)["ingested"]).to eq(2)
    end

    it "strips NUL bytes instead of failing the whole batch (Postgres text can't hold them)" do
      body = [
        { ts: "2026-05-25T12:00:00Z", container: "#{app_record.name}.web.1", message: "bin\u0000ary out" },
        { ts: "2026-05-25T12:00:01Z", container: "#{app_record.name}.web.1", message: "fine" }
      ].map(&:to_json).join("\n")
      expect {
        post "/api/v1/logs/ingest", params: body, headers: headers
      }.to change { Log.count }.by(2)
      expect(response).to have_http_status(:ok)
      expect(Log.where(container: "#{app_record.name}.web.1").pluck(:line)).to include("binary out")
    end

    it "drops image-scan container output (wokkud reads it directly; ~2.6M lines a night otherwise)" do
      create(:app_record, server: server, name: "trivy-scan-x")
      body = [
        { ts: "2026-05-25T12:00:00Z", container: "wokku-trivy-scan-7e0b753d-8e2f-4cc8-be81-f920b67a560b", message: "{\"Results\": []}" },
        { ts: "2026-05-25T12:00:01Z", container: "wokku-trivy-scan-x-web.1.ab12cd34", message: "an app named trivy-scan-x keeps its logs" },
        { ts: "2026-05-25T12:00:02Z", container: "#{app_record.name}.web.1", message: "kept" }
      ].map(&:to_json).join("\n")
      expect {
        post "/api/v1/logs/ingest", params: body, headers: headers
      }.to change { Log.count }.by(2)
      expect(JSON.parse(response.body)["ingested"]).to eq(2)
      expect(Log.where("container LIKE 'wokku-trivy-scan-7e0b%'")).to be_empty
    end

    # Vector can ship an app's lines minutes after it was deleted (2026-12-21:
    # 15-45 min late during a busy deploy window). Stored unattributed they
    # outlived the app by the 30-day orphan window.
    it "drops app-task lines whose app no longer exists on this server" do
      body = [
        { ts: "2026-05-25T12:00:00Z", container: "wokku-gone-app-web.1.xi5r7cqjod", message: "deleted app" },
        { ts: "2026-05-25T12:00:01Z", container: "wokku-#{app_record.name}-web.1.ab12cd34", message: "live app" }
      ].map(&:to_json).join("\n")
      expect {
        post "/api/v1/logs/ingest", params: body, headers: headers
      }.to change { Log.count }.by(1)
      expect(Log.where("container LIKE 'wokku-gone-app-%'")).to be_empty
    end

    # Same late-shipping gap for a deleted dedicated database.
    it "drops a database container's lines once that database is gone" do
      create(:database_service, server: server, service_type: "postgres", name: "live-db", tier_name: "basic")
      body = %w[dokku.postgres.live-db dokku.postgres.gone-db].map do |c|
        { ts: "2026-05-25T12:00:00Z", container: c, message: "db" }
      end.map(&:to_json).join("\n")
      expect {
        post "/api/v1/logs/ingest", params: body, headers: headers
      }.to change { Log.count }.by(1)
      expect(Log.where(container: "dokku.postgres.gone-db")).to be_empty
    end

    it "keeps infra, datastore, one-off and cron lines that have no app" do
      create(:database_service, server: server, service_type: "postgres", name: "some-db", tier_name: "basic")
      body = %w[wokku-buildkitd dokku.postgres.some-db dokku-shared-postgres
                wokku-run-someapp-30aae4ba wokku-cron-785f0f55-ba67-4670-94a7-85bad04cb11a].map do |c|
        { ts: "2026-05-25T12:00:00Z", container: c, message: "kept" }
      end.map(&:to_json).join("\n")
      expect {
        post "/api/v1/logs/ingest", params: body, headers: headers
      }.to change { Log.where(app_record_id: nil).count }.by(5)
    end

    it "drops the host registry's access log, but not an app named registry" do
      create(:app_record, server: server, name: "registry")
      body = %w[wokku-registry wokku-registry-web.1.ab12cd34].map do |c|
        { ts: "2026-05-25T12:00:00Z", container: c, message: "GET /v2/ 200" }
      end.map(&:to_json).join("\n")
      expect {
        post "/api/v1/logs/ingest", params: body, headers: headers
      }.to change { Log.count }.by(1)
      expect(Log.where(container: "wokku-registry")).to be_empty
    end

    it "maps wokkud Swarm task names to the app; datastores and infra stay unattributed" do
      create(:database_service, server: server, service_type: "postgres", name: "some-db", tier_name: "basic")
      body = [
        { ts: "2026-05-25T12:00:00Z", container: "wokku-#{app_record.name}-web.1.xi5r7cqjod", message: "web" },
        { ts: "2026-05-25T12:00:01Z", container: "wokku-#{app_record.name}-worker.1.ab12cd34", message: "worker" },
        { ts: "2026-05-25T12:00:02Z", container: "wokku-buildkitd", message: "infra" },
        { ts: "2026-05-25T12:00:03Z", container: "dokku.postgres.some-db", message: "db" }
      ].map(&:to_json).join("\n")
      post "/api/v1/logs/ingest", params: body, headers: headers
      by_line = Log.where(line: %w[web worker infra db]).pluck(:line, :app_record_id).to_h
      expect(by_line).to eq("web" => app_record.id, "worker" => app_record.id, "infra" => nil, "db" => nil)
    end

    it "maps container name to the app record" do
      post "/api/v1/logs/ingest", params: ndjson, headers: headers
      log = Log.where(container: "#{app_record.name}.web.1").order(:ts).first
      expect(log.app_record_id).to eq(app_record.id)
    end

    it "auto-detects the level from line content" do
      post "/api/v1/logs/ingest", params: ndjson, headers: headers
      logs = Log.where(server: server).order(:ts)
      expect(logs[0].level).to eq("info")
      expect(logs[1].level).to eq("error")
    end

    it "still ingests system containers with nil app_record_id" do
      body = { ts: "2026-05-25T12:00:00Z", container: "dokku-postgres.svc", message: "checkpoint" }.to_json
      expect {
        post "/api/v1/logs/ingest", params: body, headers: headers
      }.to change { Log.count }.by(1)
      log = Log.where(container: "dokku-postgres.svc").last
      expect(log.app_record_id).to be_nil
    end

    it "trims lines longer than MAX_LINE_BYTES" do
      huge = "x" * 20_000
      body = { ts: "2026-05-25T12:00:00Z", container: "#{app_record.name}.web.1", message: huge }.to_json
      post "/api/v1/logs/ingest", params: body, headers: headers
      log = Log.last
      expect(log.line.length).to be <= 16_384
    end

    it "returns 400 on malformed NDJSON" do
      post "/api/v1/logs/ingest", params: "not-json", headers: headers
      expect(response).to have_http_status(:bad_request)
    end

    it "returns 413 if batch exceeds MAX_LINES_PER_REQUEST" do
      huge_batch = (1..1_001).map { |i| { ts: "2026-05-25T12:00:00Z", container: "x.web.1", message: "line-#{i}" }.to_json }.join("\n")
      post "/api/v1/logs/ingest", params: huge_batch, headers: headers
      expect(response).to have_http_status(:payload_too_large)
    end

    it "skips entries with blank container" do
      body = { ts: "2026-05-25T12:00:00Z", container: "", message: "x" }.to_json
      expect {
        post "/api/v1/logs/ingest", params: body, headers: headers
      }.not_to change { Log.count }
    end

    it "skips entries with blank message" do
      body = { ts: "2026-05-25T12:00:00Z", container: "x.web.1", message: "" }.to_json
      expect {
        post "/api/v1/logs/ingest", params: body, headers: headers
      }.not_to change { Log.count }
    end
  end

  describe "authentication" do
    it "rejects requests with no token" do
      post "/api/v1/logs/ingest", params: "", headers: { "Content-Type" => "application/x-ndjson" }
      expect(response).to have_http_status(:unauthorized)
    end

    it "rejects requests with an invalid token" do
      post "/api/v1/logs/ingest", params: "", headers: { "Authorization" => "Bearer not-a-token" }
      expect(response).to have_http_status(:unauthorized)
    end

    it "accepts requests with a valid server token" do
      body = { ts: Time.current.iso8601, container: "x.web.1", message: "hi" }.to_json
      post "/api/v1/logs/ingest", params: body, headers: headers
      expect(response).to have_http_status(:ok)
    end
  end
end
