require "rails_helper"
require "rake"

RSpec.describe "wokku:logs:convert_rows" do
  let(:root) { Pathname.new(Dir.mktmpdir) }
  let(:app) { create(:app_record) }
  let(:task) { Rake::Task["wokku:logs:convert_rows"] }

  before(:all) { Rails.application.load_tasks unless Rake::Task.task_defined?("wokku:logs:convert_rows") }

  before do
    stub_const("ENV", ENV.to_hash.merge("WOKKU_LOGS_STORE" => root.to_s, "UNTIL" => "2026-12-02T00:00:00Z"))
    t = Time.utc(2026, 12, 1, 10, 0, 5)
    [ [ t, "wokku-#{app.name}-worker.1", "error", "boom" ],
      [ t + 10, "wokku-#{app.name}-web.1", nil, "a" ],
      [ t + 70, "other", nil, "b" ] ].each do |ts, c, l, line|
      Log.create!(server: app.server, app_record: app, container: c, ts: ts, level: l, line: line)
    end
    create(:dyno_allocation, app_record: app, process_type: "worker") rescue nil
    task.reenable
  end

  after { FileUtils.rm_rf(root) }

  def run(ids = app.id.to_s)
    task.reenable
    capture_stdout { task.invoke(ids) }
  end

  def capture_stdout
    old = $stdout
    $stdout = StringIO.new
    yield
    $stdout.string
  ensure
    $stdout = old
  end

  it "writes one block per minute with correct counts and readable lines" do
    out = run
    expect(app.log_blocks.order(:started_at).pluck(:line_count, :error_count)).to eq([ [ 2, 1 ], [ 1, 0 ] ])
    expect(out).not_to include("boom")
    lines = Logs::Store.search(app, limit: 10).lines
    expect(lines.map(&:line)).to contain_exactly("boom", "a", "b")
    expect(lines.find { _1.line == "boom" }.process).to eq("worker")
    expect(lines.find { _1.line == "b" }.process).to eq("web")
  end

  it "is idempotent" do
    run
    expect { run }.not_to change(LogBlock, :count)
  end

  it "writes nothing on DRY_RUN" do
    stub_const("ENV", ENV.to_hash.merge("WOKKU_LOGS_STORE" => root.to_s, "DRY_RUN" => "1").except("UNTIL"))
    out = nil
    expect { out = run }.to output(/UNTIL is not set/).to_stderr
    expect(LogBlock.count).to eq(0)
    expect(out).to include("3 rows -> 2 blocks")
  end

  it "requires UNTIL for a real run" do
    stub_const("ENV", ENV.to_hash.merge("WOKKU_LOGS_STORE" => root.to_s).except("UNTIL"))
    expect { run }.to raise_error(SystemExit).and output(/UNTIL=<iso8601> is required/).to_stderr
    expect(LogBlock.count).to eq(0)
  end

  it "rejects an unparseable UNTIL" do
    stub_const("ENV", ENV.to_hash.merge("WOKKU_LOGS_STORE" => root.to_s, "UNTIL" => "yesterday"))
    expect { run }.to raise_error(SystemExit).and output(/UNTIL/).to_stderr
  end

  it "converts only rows strictly before UNTIL and prints the cutoff" do
    # Rows at 10:00:05, 10:00:15 and 10:01:15; cut at 10:01:15 drops the last (the overlap Vector still writes).
    stub_const("ENV", ENV.to_hash.merge("WOKKU_LOGS_STORE" => root.to_s, "UNTIL" => "2026-12-01T10:01:15Z"))
    out = run
    expect(app.log_blocks.pluck(:line_count)).to eq([ 2 ])
    expect(out).to include("until=2026-12-01T10:01:15Z")
    expect(out).to include("2 rows converted")
  end

  it "accepts several comma-separated ids and warns on unknown ones" do
    other = create(:app_record)
    Log.create!(server: other.server, app_record: other, container: "c", ts: Time.utc(2026, 12, 1, 11), line: "z")
    task.reenable
    expect { capture_stdout { task.invoke(app.id.to_s, other.id.to_s, SecureRandom.uuid) } }.to output(/no such app id/).to_stderr
    expect(other.log_blocks.count).to eq(1)
    expect(app.log_blocks.count).to eq(2)
  end

  it "truncates oversized lines to 16384 bytes" do
    Log.create!(server: app.server, app_record: app, container: "c", ts: Time.utc(2026, 12, 1, 12), line: "é" * 10_000)
    run
    m = Logs::Store.search(app, limit: 10).lines.map(&:line).max_by(&:size)
    expect(m).to end_with(" …[truncated]")
    expect(m.bytesize).to be <= 16_384 + " …[truncated]".bytesize
    expect(m).to be_valid_encoding
  end
end
