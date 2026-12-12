require "rails_helper"

RSpec.describe Logs::ConfigBuilder do
  before { allow(Logs::Destination).to receive(:public?).and_return(true) }
  let(:server) { create(:server) }
  let!(:app) { create(:app_record, server: server) }

  it "lists enabled drains with decrypted tokens and a stable etag" do
    d = create(:log_drain, app_record: app)
    create(:log_drain, app_record: app, enabled: false, url: "https://off.logs.example.com/x")
    create(:log_drain, app_record: create(:app_record))
    json = described_class.new(server).as_json
    entry = json["apps"][app.name]
    expect(entry).to include("rate_limit" => 200, "burst" => 2000)
    expect(entry["retention_days"]).to be_a(Integer)
    expect(entry["drains"]).to eq([ { "id" => d.id, "kind" => "https", "url" => d.url, "token" => "drain-token" } ])
    expect(json["apps"].keys).to eq([ app.name ])
    expect(described_class.new(server).etag).to eq(described_class.new(server).etag)
  end
end
