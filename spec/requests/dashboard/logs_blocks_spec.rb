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

  it "still reads Log rows when the flag is off" do
    Log.create!(server: app_rec.server, app_record: app_rec, container: "c", ts: 1.hour.ago, line: "from table", level: "info")
    get dashboard_app_logs_path(app_rec, deferred: 1)
    expect(response.body).to include("from table")
  end
end
