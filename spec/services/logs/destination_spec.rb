require "rails_helper"

RSpec.describe Logs::Destination do
  # Control-plane host (wokku.cloud) resolves elsewhere so it never collides.
  def stub_dns(*addrs)
    allow(Resolv).to receive(:getaddresses) { |h| h == "wokku.cloud" ? [ "203.0.113.1" ] : addrs }
  end

  it "accepts a public address" do
    stub_dns("93.184.216.34")
    expect(described_class.public?("https://logs.example.com/x")).to be(true)
  end

  %w[
    127.0.0.1 10.1.2.3 172.16.0.1 192.168.1.1 100.64.0.1 169.254.169.254
    0.1.2.3 198.18.0.1 240.0.0.1 224.0.0.1
    ::1 :: fe80::1 fc00::1 fd12::1 ff02::1 fec0::1 ::1.2.3.4 64:ff9b::808:808 2001::1 2002:808:808::
    ::ffff:10.0.0.1 ::ffff:127.0.0.1
  ].each do |ip|
    it "blocks literal #{ip}" do
      host = ip.include?(":") ? "[#{ip}]" : ip
      expect(described_class.public?("https://#{host}/")).to be(false)
    end
  end

  it "blocks when any resolved address is blocked" do
    stub_dns("93.184.216.34", "10.0.0.1")
    expect(described_class.public?("https://logs.example.com")).to be(false)
  end

  it "fails closed when the host resolves to nothing" do
    stub_dns
    expect(described_class.public?("https://nope.example.com")).to be(false)
  end

  it "fails closed on an unparseable URL" do
    expect(described_class.public?("https://exa mple.com")).to be(false)
    expect(described_class.public?("")).to be(false)
  end

  it "blocks the control plane host's addresses" do
    allow(Wokku.config).to receive(:control_plane_host).and_return("cp.example.com")
    stub_dns("93.184.216.99")
    expect(described_class.public?("https://logs.example.com")).to be(false)
  end

  it "blocks the address of any known server" do
    create(:server, host: "203.0.113.7")
    expect(described_class.public?("https://203.0.113.7/")).to be(false)
  end
end
