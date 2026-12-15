require "rails_helper"

RSpec.describe Routers::ConfigBuilder, "errors host" do
  let(:server) { create(:server) }

  before { allow(Wokku.config).to receive(:owned_domains).and_return([ "wokku.cloud" ]) }

  def entries(srv = server) = described_class.new(srv).as_json["apps"].select { |a| a["name"] == "wokku-errors" }

  it "routes the errors host to the local wokkud errors unit when enabled" do
    server.update!(wokkud_errors_enabled: true, errors_host: "errors.wokku.cloud")
    expect(entries).to eq([ {
      "name" => "wokku-errors", "container_port" => 0,
      "domains" => [ { "hostname" => "errors.wokku.cloud", "tls" => "wildcard" } ],
      "upstreams" => [ { "dial" => "127.0.0.1:9781" } ]
    } ])
  end

  it "uses on_demand TLS for a host outside the wildcard zones" do
    server.update!(wokkud_errors_enabled: true, errors_host: "errors.example.com")
    expect(entries.first["domains"].first["tls"]).to eq("on_demand")
  end

  it "honours WOKKUD_ERRORS_ADDR" do
    server.update!(wokkud_errors_enabled: true, errors_host: "errors.wokku.cloud")
    stub_const("ENV", ENV.to_h.merge("WOKKUD_ERRORS_ADDR" => "127.0.0.1:9999"))
    expect(entries.first["upstreams"]).to eq([ { "dial" => "127.0.0.1:9999" } ])
  end

  it "adds nothing, leaving the version hash byte-identical, when disabled" do
    builder = described_class.new(server)
    baseline = Digest::SHA256.hexdigest(JSON.generate(
      builder.as_json.merge("apps" => builder.send(:control_plane_entries) + builder.send(:static_entries) + builder.send(:app_entries))
    ))
    expect(entries).to be_empty
    expect(builder.version).to eq(baseline)
  end
end
