require "rails_helper"

RSpec.describe Errors::ConfigBuilder do
  let(:server) { create(:server, wokkud_errors_enabled: true, errors_host: "errors.example.com") }
  let!(:app) { create(:app_record, server: server) }
  let(:month) { Time.now.utc.strftime("%Y-%m") }

  def entry = described_class.new(server).as_json[:apps].first

  it "lists this server's apps with limits and the public key" do
    create(:app_record)
    json = described_class.new(server).as_json
    expect(json[:enabled]).to be(true)
    expect(json[:apps].size).to eq(1)
    expect(entry).to eq(app_id: app.id, project_id: app.reload.errors_project_id, public_key: app.errors_public_key, per_second: 10, burst: 50, over_monthly_cap: false)
  end

  it "flags the cap only for the current month" do
    app.update_columns(errors_month: month, errors_monthly_count: 50_000)
    expect(entry[:over_monthly_cap]).to be(true)
    app.update_columns(errors_month: "2000-01")
    expect(entry[:over_monthly_cap]).to be(false)
  end

  it "has a version that changes with the content" do
    v = described_class.new(server).version
    expect(described_class.new(server).version).to eq(v)
    app.update_columns(errors_month: month, errors_monthly_count: 50_000)
    expect(described_class.new(server).version).not_to eq(v)
  end
end
