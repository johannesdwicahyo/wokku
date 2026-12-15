require "rails_helper"
require "zlib"
require "stringio"

RSpec.describe "agent errors endpoints" do
  let(:server) { create(:server, wokkud_errors_enabled: true, errors_host: "errors.example.com") }
  let(:headers) { { "Authorization" => "Bearer #{server.ingest_token}" } }
  let!(:app_rec) { create(:app_record, server: server) }
  let(:month) { Time.now.utc.strftime("%Y-%m") }

  def gz(s) = StringIO.new.tap { |io| w = Zlib::GzipWriter.new(io); w.write(s); w.close }.string

  describe "auth" do
    it "401s without a token" do
      get "/api/v1/agent/errors/config"
      expect(response).to have_http_status(:unauthorized)
      post "/api/v1/agent/errors/status"
      expect(response).to have_http_status(:unauthorized)
      post "/api/v1/agent/errors/events"
      expect(response).to have_http_status(:unauthorized)
    end
  end

  describe "config" do
    it "returns 200 with an ETag, then 304" do
      get "/api/v1/agent/errors/config", headers: headers
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body["apps"].map { |a| a["app_id"] }).to eq([ app_rec.id ])
      etag = response.headers["ETag"]
      get "/api/v1/agent/errors/config", headers: headers.merge("If-None-Match" => etag)
      expect(response).to have_http_status(:not_modified)
    end

    it "omits apps from other servers" do
      other = create(:app_record)
      get "/api/v1/agent/errors/config", headers: headers
      expect(response.parsed_body["apps"].map { |a| a["app_id"] }).not_to include(other.id)
    end
  end

  describe "status" do
    def report(body) = post("/api/v1/agent/errors/status", params: body.to_json, headers: headers.merge("Content-Type" => "application/json"))

    it "stores status and increments the counter, flipping over_monthly_cap at the cap" do
      report(accepted: { app_rec.id => 49_999 }, dropped: { app_rec.id => { rate: 2 }, "_host" => { upstream: 3 } })
      expect(response).to have_http_status(:no_content)
      expect(app_rec.reload.errors_monthly_count).to eq(49_999)
      expect(app_rec.errors_month).to eq(month)
      expect(server.reload.errors_status["dropped"]["_host"]).to eq("upstream" => 3)
      expect(server.errors_status_at).to be_present
      expect(Errors::ConfigBuilder.new(server).as_json[:apps].first[:over_monthly_cap]).to be(false)
      report(accepted: { app_rec.id => 1 })
      expect(app_rec.reload.errors_monthly_count).to eq(50_000)
      expect(Errors::ConfigBuilder.new(server).as_json[:apps].first[:over_monthly_cap]).to be(true)
    end

    it "adds monthly_cap drops to the count so the banner can show what was not recorded" do
      app_rec.update_columns(errors_month: month, errors_monthly_count: 50_000)
      report(accepted: { app_rec.id => 2 }, dropped: { app_rec.id => { monthly_cap: 7, rate: 4 } })
      expect(app_rec.reload.errors_monthly_count).to eq(50_009)
    end

    it "resets the count on a new month" do
      app_rec.update_columns(errors_month: "2000-01", errors_monthly_count: 40_000)
      report(accepted: { app_rec.id => 5 })
      expect(app_rec.reload.errors_monthly_count).to eq(5)
      expect(app_rec.errors_month).to eq(month)
    end

    it "ignores apps on other servers and _host" do
      other = create(:app_record)
      report(accepted: { other.id => 9, "_host" => 1 })
      expect(other.reload.errors_monthly_count).to eq(0)
    end
  end

  describe "events" do
    let(:ingest) { class_double("Errors::Ingest", call: nil) }
    before { stub_const("Errors::Ingest", ingest) }

    def send_events(body, enc: "gzip")
      post "/api/v1/agent/errors/events", params: body, headers: headers.merge("Content-Type" => "application/x-ndjson", "Content-Encoding" => enc)
    end

    def line(id) = { app_id: id, received_at: "2026-12-15T00:00:00Z", event: { message: "boom" } }.to_json

    it "passes parsed lines to Ingest, skipping foreign apps" do
      other = create(:app_record)
      expect(ingest).to receive(:call) do |server:, lines:|
        expect(server).to eq(self.server)
        expect(lines.map { |l| l["app_id"] }).to eq([ app_rec.id ])
      end
      send_events(gz([ line(app_rec.id), line(other.id) ].join("\n") + "\n"))
      expect(response).to have_http_status(:accepted)
    end

    it "400s on bad gzip" do
      send_events("not gzip")
      expect(response).to have_http_status(:bad_request)
    end

    it "skips an unparseable line and ingests the rest" do
      expect(ingest).to receive(:call) { |lines:, **| expect(lines.map { |l| l["app_id"] }).to eq([ app_rec.id ]) }
      allow(Rails.logger).to receive(:warn)
      send_events(gz("{nope\n" + line(app_rec.id) + "\n"))
      expect(response).to have_http_status(:accepted)
      expect(Rails.logger).to have_received(:warn).with(a_string_including("1 unparseable"))
    end

    it "accepts lines nested deeper than JSON's default limit" do
      deep = JSON.generate({ app_id: app_rec.id, received_at: "2026-12-15T00:00:00Z", event: { extra: 150.times.reduce(1) { |a, _| [ a ] } } }, max_nesting: false)
      expect(ingest).to receive(:call) { |lines:, **| expect(lines.size).to eq(1) }
      send_events(gz(deep + "\n"))
      expect(response).to have_http_status(:accepted)
    end

    it "400s when decompressed size exceeds 32 MiB" do
      send_events(gz("a" * (32 * 1024 * 1024 + 1)))
      expect(response).to have_http_status(:bad_request)
    end
  end
end
