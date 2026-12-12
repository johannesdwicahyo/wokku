require "rails_helper"

RSpec.describe LogDrain do
  before do
    allow(Resolv).to receive(:getaddresses) { |h| h.end_with?("wokku.cloud") ? [ "203.0.113.1" ] : [ "93.184.216.34" ] }
  end

  it "is valid for a public https URL" do
    expect(build(:log_drain, url: "https://in.logs.betterstack.com")).to be_valid
  end

  it "is valid for syslog+tls://host:port" do
    expect(build(:log_drain, kind: "syslog", url: "syslog+tls://logs.example.com:6514")).to be_valid
  end

  [ "https://10.0.0.5/x", "https://169.254.169.254", "http://example.com" ].each do |url|
    it "rejects #{url}" do
      expect(build(:log_drain, url: url)).not_to be_valid
    end
  end

  it "rejects non-TLS syslog" do
    expect(build(:log_drain, kind: "syslog", url: "syslog://logs.example.com:514")).not_to be_valid
  end

  it "rejects a fourth drain on one app" do
    app = create(:app_record)
    create_list(:log_drain, 3, app_record: app)
    expect(build(:log_drain, app_record: app)).not_to be_valid
  end

  it "allows editing one of three existing drains" do
    app = create(:app_record)
    drains = create_list(:log_drain, 3, app_record: app)
    expect(drains.first).to be_valid
  end

  it "encrypts the token at rest" do
    drain = create(:log_drain, token: "s3cret")
    raw = described_class.connection.select_value("SELECT token FROM log_drains WHERE id = '#{drain.id}'")
    expect(raw).not_to eq("s3cret")
    expect(drain.reload.token).to eq("s3cret")
  end
end
