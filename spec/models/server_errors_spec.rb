require "rails_helper"

RSpec.describe Server, "errors host" do
  let(:domain) { Wokku.config.canonical_domain }

  before { Server.destroy_all } # fixtures ship two servers

  it "defaults off" do
    expect(build(:server).wokkud_errors_enabled).to be(false)
  end

  it "resolves to errors.<canonical domain> for the only server" do
    server = create(:server)
    expect(server.errors_host_resolved).to eq("errors.#{domain}")
    expect(server.update(wokkud_errors_enabled: true)).to be(true)
  end

  it "resolves an explicit host as is" do
    expect(create(:server, errors_host: "errors.example.com").errors_host_resolved).to eq("errors.example.com")
  end

  it "has no default once there are two servers, and refuses enabling without a host" do
    create(:server)
    second = create(:server)
    expect(second.errors_host_resolved).to be_nil
    expect(second.update(wokkud_errors_enabled: true)).to be(false)
    expect(second.errors[:errors_host]).to be_present
    expect(second.update(wokkud_errors_enabled: true, errors_host: "e2.example.com")).to be(true)
  end

  it "keeps a non-blank errors_host unique across servers" do
    create(:server, errors_host: "errors.example.com")
    expect(build(:server, errors_host: "errors.example.com")).not_to be_valid
    expect(build(:server, errors_host: "")).to be_valid
  end

  it "pins the default host on enable, so a second server doesn't strip the first one's DSN" do
    first = create(:server)
    app = create(:app_record, server: first)
    first.update!(wokkud_errors_enabled: true)
    expect(first.reload.errors_host).to eq("errors.#{domain}")
    dsn = app.errors_dsn
    expect(dsn).to be_present
    create(:server)
    expect(app.reload.errors_dsn).to eq(dsn)
  end
end
