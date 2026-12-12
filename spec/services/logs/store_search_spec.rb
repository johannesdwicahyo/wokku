require "rails_helper"

RSpec.describe Logs::Store, ".search" do
  let(:app_rec) { app_records(:one) }
  let(:base) { Time.utc(2026, 12, 12, 10, 0, 0) }
  let(:root) { Pathname.new(Dir.mktmpdir) }

  before { allow(Logs::Store).to receive(:root).and_return(root) }
  after { FileUtils.rm_rf(root) }

  def write_block(minute, rows, error_count: 0)
    rel = "#{app_rec.id}/b#{minute}.ndjson.gz"
    FileUtils.mkdir_p(root.join(rel).dirname)
    Zlib::GzipWriter.open(root.join(rel).to_s) do |gz|
      rows.each { |r| gz.write(JSON.generate(r) + "\n") }
    end
    ts = base + minute * 60
    create(:log_block, app_record: app_rec, started_at: ts, ended_at: ts + 59, path: rel,
                       error_count: error_count, line_count: rows.size)
  end

  def row(minute, sec, msg, p: "web", l: "info")
    { t: (base + minute * 60 + sec).iso8601(9), p: p, c: "c-#{p}", s: "stdout", l: l, m: msg }
  end

  let!(:b0) { write_block(0, [ row(0, 1, "a1"), row(0, 2, "a2", p: "worker") ]) }
  let!(:b1) { write_block(1, [ row(1, 1, "Hello World"), row(1, 2, "b2", l: "error") ], error_count: 1) }
  let!(:b2) { write_block(2, [ row(2, 1, "c1"), row(2, 2, "c2") ]) }

  it "returns lines newest first across blocks" do
    expect(described_class.search(app_rec).lines.map(&:line)).to eq(%w[c2 c1 b2 Hello\ World a2 a1])
  end

  it "matches q case-insensitively as a substring" do
    expect(described_class.search(app_rec, q: "hello wor").lines.map(&:line)).to eq([ "Hello World" ])
  end

  it "skips blocks without errors when level is error" do
    opened = []
    allow(Zlib::GzipReader).to receive(:open).and_wrap_original { |m, path, *a, &blk| opened << path; m.call(path, *a, &blk) }
    res = described_class.search(app_rec, level: "error")
    expect(res.lines.map(&:line)).to eq([ "b2" ])
    expect(opened).to eq([ root.join(b1.path).to_s ])
  end

  it "filters on the process" do
    expect(described_class.search(app_rec, process: "worker").lines.map(&:line)).to eq([ "a2" ])
  end

  it "paginates with before without overlap or gaps" do
    seen = []
    cursor = nil
    4.times do
      res = described_class.search(app_rec, limit: 2, before: cursor)
      seen.concat(res.lines.map(&:line))
      cursor = res.cursor
      break unless cursor
    end
    expect(seen).to eq(%w[c2 c1 b2 Hello\ World a2 a1])
  end

  it "does not drop equal timestamps across pages" do
    write_block(3, [ row(3, 1, "t1"), row(3, 1, "t2"), row(3, 1, "t3") ])
    seen = []
    cursor = nil
    5.times do
      res = described_class.search(app_rec, limit: 2, before: cursor)
      seen.concat(res.lines.map(&:line))
      cursor = res.cursor or break
    end
    expect(seen.size).to eq(9)
    expect(seen.uniq.size).to eq(9)
  end

  it "skips missing and corrupt block files" do
    File.delete(root.join(b2.path))
    File.write(root.join(b1.path), "not gzip")
    expect(described_class.search(app_rec).lines.map(&:line)).to eq(%w[a2 a1])
  end

  it "truncates past the scan budget and the cursor resumes without duplicates" do
    stub_const("Logs::Store::SCAN_BUDGET_BYTES", 1)
    seen = []
    cursor = nil
    res = nil
    10.times do
      res = described_class.search(app_rec, before: cursor)
      seen.concat(res.lines.map(&:line))
      cursor = res.cursor or break
    end
    expect(described_class.search(app_rec).truncated).to be(true)
    expect(seen).to eq(%w[c2 c1 b2 Hello\ World a2 a1])
  end

  it "returns timestamps in the app time zone, like Log rows" do
    ts = Time.use_zone("Asia/Jakarta") { described_class.search(app_rec).lines.first.ts }
    expect(ts.time_zone.name).to eq("Asia/Jakarta")
    expect(ts.strftime("%H:%M:%S")).to eq("17:02:02")
  end

  it "falls back to Log.detect_level for lines without a level" do
    write_block(3, [ row(3, 1, "plain text", l: ""), row(3, 2, "DEBUG details", l: "") ])
    expect(described_class.search(app_rec, level: "info").lines.map(&:line)).to include("plain text")
    expect(described_class.search(app_rec, level: "debug").lines.map(&:line)).to eq([ "DEBUG details" ])
    expect(described_class.search(app_rec).lines.first(2).map(&:level)).to eq(%w[debug info])
  end
end
