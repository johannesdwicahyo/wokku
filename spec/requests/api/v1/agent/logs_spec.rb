require "rails_helper"
require "zlib"
require "stringio"

RSpec.describe "agent logs endpoints" do
  let(:server) { create(:server) }
  let(:headers) { { "Authorization" => "Bearer #{server.ingest_token}" } }
  let!(:app_rec) { create(:app_record, server: server) }
  let(:store) { Dir.mktmpdir }
  let(:body) { s = StringIO.new; gz = Zlib::GzipWriter.new(s); gz.write(%({"m":"hi"}\n)); gz.close; s.string }
  let(:sha) { Digest::SHA256.hexdigest(body) }
  let(:start_ms) { 1_765_500_000_000 }

  before { allow(Logs::Destination).to receive(:public?).and_return(true) }
  before { stub_const("ENV", ENV.to_h.merge("WOKKU_LOGS_STORE" => store)) }
  after { FileUtils.rm_rf(store) }

  def upload(payload: body, app_name: app_rec.name, sha256: sha, hdrs: headers, extra: {})
    post "/api/v1/agent/logs/blocks", params: payload, headers: hdrs.merge(
      "Content-Type" => "application/gzip", "X-Wokku-App" => app_name, "X-Wokku-Start" => start_ms.to_s,
      "X-Wokku-End" => (start_ms + 60_000).to_s, "X-Wokku-Lines" => "1", "X-Wokku-Errors" => "0", "X-Wokku-Sha256" => sha256
    ).merge(extra)
  end

  describe "blocks" do
    it "stores a block, then reports a duplicate" do
      expect { upload }.to change(LogBlock, :count).by(1)
      expect(response).to have_http_status(:created)
      date = Time.at(start_ms / 1000).utc.strftime("%Y-%m-%d")
      path = Pathname(store).join(app_rec.id, date, "#{start_ms}-#{start_ms + 60_000}-#{sha[0, 8]}.ndjson.gz")
      expect(path.read(mode: "rb")).to eq(body)
      expect(LogBlock.last.path).to eq(path.relative_path_from(Pathname(store)).to_s)
      expect { upload }.not_to change(LogBlock, :count)
      expect(response).to have_http_status(:ok)
      expect(Dir[File.join(store, "**/*")].select { |f| File.file?(f) }.size).to eq(1)
    end

    it "rejects a sha mismatch and leaves no file" do
      upload(sha256: "0" * 64)
      expect(response).to have_http_status(:unprocessable_content)
      expect(Dir[File.join(store, "**/*")].select { |f| File.file?(f) }).to be_empty
    end

    it "rejects a body over 8 MiB" do
      big = "a" * (8 * 1024 * 1024 + 1)
      upload(payload: big, sha256: Digest::SHA256.hexdigest(big))
      expect(response).to have_http_status(:content_too_large)
    end

    it "discards blocks for unknown apps and apps on other servers" do
      upload(app_name: "nope")
      expect(response).to have_http_status(:accepted)
      other = create(:app_record)
      upload(app_name: other.name)
      expect(response).to have_http_status(:accepted)
      expect(LogBlock.count).to eq(0)
      expect(Dir[File.join(store, "**/*")].select { |f| File.file?(f) }).to be_empty
    end

    it "422s out-of-range numeric headers" do
      [ { "X-Wokku-Lines" => "3000000000" }, { "X-Wokku-Errors" => "-1" },
        { "X-Wokku-End" => (start_ms - 1).to_s }, { "X-Wokku-End" => (start_ms + 90_000_000).to_s },
        { "X-Wokku-Start" => ((Time.now.to_f + 3 * 86_400) * 1000).to_i.to_s, "X-Wokku-End" => ((Time.now.to_f + 3 * 86_400) * 1000).to_i.to_s } ].each do |extra|
        upload(extra: extra)
        expect(response).to have_http_status(:unprocessable_content), extra.inspect
      end
      expect(LogBlock.count).to eq(0)
      expect(Dir[File.join(store, "**/*")].select { |f| File.file?(f) }).to be_empty
    end

    it "5xxs and leaves no file when the row insert fails" do
      allow(LogBlock).to receive(:create!).and_raise(ActiveRecord::InvalidForeignKey)
      expect { upload }.to raise_error(ActiveRecord::InvalidForeignKey)
      expect(Dir[File.join(store, "**/*")].select { |f| File.file?(f) }).to be_empty
    end

    it "rejects bad headers and missing token" do
      upload(sha256: "zz")
      expect(response).to have_http_status(:unprocessable_content)
      upload(hdrs: {})
      expect(response).to have_http_status(:unauthorized)
    end
  end

  describe "config" do
    it "supports ETag and 304" do
      get "/api/v1/agent/logs/config", headers: headers
      expect(response).to have_http_status(:ok)
      etag = response.headers["ETag"]
      expect(etag).to match(/\A"\h{64}"\z/)
      get "/api/v1/agent/logs/config", headers: headers.merge("If-None-Match" => etag)
      expect(response).to have_http_status(:not_modified)
      create(:log_drain, app_record: app_rec)
      get "/api/v1/agent/logs/config", headers: headers.merge("If-None-Match" => etag)
      expect(response).to have_http_status(:ok)
      expect(response.headers["ETag"]).not_to eq(etag)
      expect(response.parsed_body["apps"][app_rec.name]["drains"].size).to eq(1)
    end
  end

  describe "status" do
    it "stores gauges and updates own drains only" do
      mine = create(:log_drain, app_record: app_rec)
      theirs = create(:log_drain, app_record: create(:app_record))
      server.update_columns(heartbeat_at: 1.hour.ago, heartbeat_status: "ok", vitals: { "docker" => "ok" })
      before = server.reload.slice(:heartbeat_at, :heartbeat_status, :vitals, :agent_version, :updated_at)
      payload = { drains: [
        { id: mine.id, last_error: "boom" + "x" * 2000, last_success_at: "2026-12-12T01:02:03Z", dropped: 2 },
        { id: theirs.id, last_error: "hax", last_success_at: "0001-01-01T00:00:00Z", dropped: 0 }
      ], dropped: {}, disk_bytes: 123, pruned_unuploaded: 4 }
      post "/api/v1/agent/logs/status", params: payload.to_json, headers: headers.merge("Content-Type" => "application/json")
      expect(response).to have_http_status(:no_content)
      server.reload
      expect(server.logs_status["disk_bytes"]).to eq(123)
      expect(server.logs_status_at).to be_present
      expect(server.slice(:heartbeat_at, :heartbeat_status, :vitals, :agent_version, :updated_at)).to eq(before)
      expect(mine.reload.last_error.size).to eq(1000)
      expect(server.logs_status["drains"].first["last_error"].size).to eq(1000)
      expect(mine.last_success_at).to eq(Time.utc(2026, 12, 12, 1, 2, 3))
      expect(theirs.reload.last_error).to be_nil

      post "/api/v1/agent/logs/status", params: { drains: [ { id: mine.id, last_error: "", last_success_at: "0001-01-01T00:00:00Z" } ], disk_bytes: 50 }.to_json,
                                        headers: headers.merge("Content-Type" => "application/json")
      expect(mine.reload.last_success_at).to be_nil
      expect(server.reload.logs_status["disk_bytes"]).to eq(50)
    end
  end
end
