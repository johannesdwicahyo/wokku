require "rails_helper"

RSpec.describe "Dashboard logs from blocks", type: :request do
  include Devise::Test::IntegrationHelpers

  let(:app_rec) { app_records(:one) }
  let(:root) { Pathname.new(Dir.mktmpdir) }

  before do
    sign_in users(:one)
    allow(Logs::Store).to receive(:root).and_return(root)
  end
  after { FileUtils.rm_rf(root) }

  def block_with(msg)
    rel = "#{app_rec.id}/x.ndjson.gz"
    FileUtils.mkdir_p(root.join(rel).dirname)
    Zlib::GzipWriter.open(root.join(rel).to_s) do |gz|
      gz.write(JSON.generate(t: 1.minute.ago.utc.iso8601(9), p: "web", c: "c", s: "stdout", l: "info", m: msg) + "\n")
    end
    create(:log_block, app_record: app_rec, started_at: 2.minutes.ago, ended_at: 30.seconds.ago, path: rel)
  end

  it "renders block lines escaped when the flag is on" do
    app_rec.server.update_columns(wokkud_logs_enabled: true)
    block_with("<script>alert(1)</script> hi")
    get dashboard_app_logs_path(app_rec, deferred: 1)
    expect(response.body).to include("&lt;script&gt;alert(1)&lt;/script&gt; hi")
    expect(response.body).not_to include("<script>alert(1)")
  end

  it "says when a search stopped early at the scan budget" do
    app_rec.server.update_columns(wokkud_logs_enabled: true)
    block_with("busy")
    stub_const("Logs::Store::SCAN_BUDGET_BYTES", 0)
    create(:log_block, app_record: app_rec, started_at: 3.hours.ago, ended_at: 2.hours.ago, path: "#{app_rec.id}/missing.ndjson.gz")
    get dashboard_app_logs_path(app_rec, deferred: 1, q: "nomatch")
    expect(response.body).to include(I18n.t("logs.search_truncated"))
  end

  it "does not show the stopped-early note for a complete search" do
    app_rec.server.update_columns(wokkud_logs_enabled: true)
    block_with("busy")
    get dashboard_app_logs_path(app_rec, deferred: 1)
    expect(response.body).not_to include(I18n.t("logs.search_truncated"))
  end

  it "still reads Log rows when the flag is off" do
    Log.create!(server: app_rec.server, app_record: app_rec, container: "c", ts: 1.hour.ago, line: "from table", level: "info")
    get dashboard_app_logs_path(app_rec, deferred: 1)
    expect(response.body).to include("from table")
  end

  it "glance returns the last N lines when the newest is fresh, flag on" do
    app_rec.server.update_columns(wokkud_logs_enabled: true)
    rel = "#{app_rec.id}/g.ndjson.gz"
    FileUtils.mkdir_p(root.join(rel).dirname)
    Zlib::GzipWriter.open(root.join(rel).to_s) do |gz|
      [ 10.minutes.ago, 5.minutes.ago, 10.seconds.ago ].each_with_index do |t, i|
        gz.write(JSON.generate(t: t.utc.iso8601(9), p: "web", c: "c", s: "stdout", l: "", m: "g#{i}") + "\n")
      end
    end
    create(:log_block, app_record: app_rec, started_at: 11.minutes.ago, ended_at: 5.seconds.ago, path: rel)
    get dashboard_app_logs_path(app_rec), params: { glance: true, lines: 5 }
    expect(response.body).to include("g0", "g1", "g2")
  end
end
