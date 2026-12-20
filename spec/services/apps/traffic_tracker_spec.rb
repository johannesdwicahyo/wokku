require "rails_helper"

RSpec.describe Apps::TrafficTracker do
  let(:server) { create(:server) }
  let(:app) { create(:app_record, server: server, name: "shop") }
  let(:bounds) { [ 0.005, 0.01, 0.025, 0.05, 0.1, 0.25, 0.5, 1, 2.5, 5, 10 ] }
  let(:t0) { Time.utc(2026, 12, 16, 10, 2, 0) }

  before do
    create(:domain, app_record: app, hostname: "shop.wokku.app")
    allow(Rails).to receive(:cache).and_return(ActiveSupport::Cache::MemoryStore.new)
  end

  # cumulative 12-slot histogram with n requests in the 50-100ms bucket (index 4)
  def entry(n2xx: 0, n3xx: 0, n4xx: 0, n5xx: 0, at: 4)
    n = n2xx + n3xx + n4xx + n5xx
    { "classes" => { "2xx" => n2xx, "3xx" => n3xx, "4xx" => n4xx, "5xx" => n5xx },
      "buckets" => Array.new(12) { |i| i >= at ? n : 0 }, "sum" => n * 0.07, "count" => n }
  end

  def call(traffic, now: t0, b: bounds)
    described_class.call(server, traffic, b, now: now)
  end

  def row = RequestAggregate.find_by(app_record_id: app.id)

  it "stores a baseline on first observation and writes no row" do
    call({ "shop.wokku.app" => entry(n2xx: 10) })
    expect(app.reload.traffic_seen["count"]).to eq(10)
    expect(RequestAggregate.count).to eq(0)
  end

  it "writes class deltas and de-cumulated histogram deltas on the second beat" do
    call({ "shop.wokku.app" => entry(n2xx: 10) })
    call({ "shop.wokku.app" => entry(n2xx: 18, n4xx: 2, n5xx: 1) }, now: t0 + 60)
    r = row
    expect([ r.count_2xx, r.count_3xx, r.error_4xx, r.error_5xx ]).to eq([ 8, 0, 2, 1 ])
    expect(r.duration_buckets).to eq([ 0, 0, 0, 0, 11, 0, 0, 0, 0, 0, 0, 0 ])
    expect(r.req_count).to eq(0)
    expect(r.p95_ms).to eq(RequestAggregate.percentile_ms(r.duration_buckets, 0.95))
  end

  it "treats a decrease in the summed count as a reset (current values are the delta)" do
    call({ "shop.wokku.app" => entry(n2xx: 100) })
    call({ "shop.wokku.app" => entry(n2xx: 7, n5xx: 1) }, now: t0 + 60)
    r = row
    expect([ r.count_2xx, r.error_5xx ]).to eq([ 7, 1 ])
    expect(r.duration_buckets).to all(be >= 0)
  end

  it "re-baselines without a row when the host set changes" do
    call({ "shop.wokku.app" => entry(n2xx: 10) })
    create(:domain, app_record: app, hostname: "shop.example.com")
    app.reload
    call({ "shop.wokku.app" => entry(n2xx: 12), "shop.example.com" => entry(n2xx: 5000) }, now: t0 + 60)
    expect(RequestAggregate.count).to eq(0)
    expect(app.reload.traffic_seen["count"]).to eq(5012)
  end

  it "subtracts uptime probes from the class they were answered with, draining only the class tallies" do
    Apps::VisitTracker.note_probe(app, [ 301, 200 ])
    Apps::VisitTracker.note_probe(app, [ 404 ])
    call({ "shop.wokku.app" => entry(n2xx: 10) })
    call({ "shop.wokku.app" => entry(n2xx: 20, n3xx: 1, n4xx: 3) }, now: t0 + 60)
    expect([ row.count_2xx, row.count_3xx, row.error_4xx ]).to eq([ 9, 0, 2 ])
    expect(Apps::VisitTracker.take_probe_classes(app).values).to all(eq(0))
    expect(Apps::VisitTracker.take_probes(app)).to eq(3) # req_count side untouched
  end

  it "floors each class at 0 when probes exceed the delta" do
    3.times { Apps::VisitTracker.note_probe(app, [ 404 ]) }
    call({ "shop.wokku.app" => entry(n2xx: 10) })
    call({ "shop.wokku.app" => entry(n2xx: 12, n4xx: 1) }, now: t0 + 60)
    expect([ row.count_2xx, row.error_4xx ]).to eq([ 2, 0 ])
  end

  it "flags asleep_or_waking when sleeping or woken in this or the previous bucket" do
    app.update_columns(woke_at: t0 - 6.minutes)
    call({ "shop.wokku.app" => entry(n2xx: 1) })
    call({ "shop.wokku.app" => entry(n2xx: 2) }, now: t0 + 60)
    expect(row.asleep_or_waking).to be true

    RequestAggregate.delete_all
    app.update_columns(woke_at: t0 - 30.minutes, status: AppRecord.statuses[:sleeping])
    call({ "shop.wokku.app" => entry(n2xx: 3) }, now: t0 + 120)
    expect(row.asleep_or_waking).to be true

    RequestAggregate.delete_all
    app.update_columns(status: AppRecord.statuses[:running])
    call({ "shop.wokku.app" => entry(n2xx: 4) }, now: t0 + 180)
    expect(row.asleep_or_waking).to be false
  end

  { "in maintenance mode" => { maintenance_mode: true }, "stopped" => { status: AppRecord.statuses[:stopped] } }.each do |label, cols|
    it "flags the bucket when the app is #{label}, so its 5xx open no alert" do
      app.update_columns(cols)
      call({ "shop.wokku.app" => entry(n2xx: 0) })
      call({ "shop.wokku.app" => entry(n5xx: 500) }, now: t0 + 1.minute)
      call({ "shop.wokku.app" => entry(n5xx: 1000) }, now: t0 + 6.minutes)
      expect(RequestAggregate.where(app_record_id: app.id).pluck(:asleep_or_waking)).to eq([ true, true ])
      expect(Traffic::Evaluate.call(app, now: t0 + 9.minutes)).to eq([])
    end
  end

  it "flags a gap when the previous observation is over 10 minutes old" do
    call({ "shop.wokku.app" => entry(n2xx: 10) })
    call({ "shop.wokku.app" => entry(n2xx: 12) }, now: t0 + 11.minutes)
    expect(row.gap).to be true
  end

  it "writes nothing and does not raise on bounds mismatch or nil host_traffic" do
    expect { call({ "shop.wokku.app" => entry(n2xx: 10) }, b: [ 0.1, 1 ]) }.not_to raise_error
    expect { call(nil) }.not_to raise_error
    expect { call({}) }.not_to raise_error
    expect(app.reload.traffic_seen).to be_blank
    expect(RequestAggregate.count).to eq(0)
  end

  it "accumulates two heartbeats in one bucket and recomputes p95" do
    call({ "shop.wokku.app" => entry(n2xx: 10) })
    call({ "shop.wokku.app" => entry(n2xx: 20) }, now: t0 + 30)
    call({ "shop.wokku.app" => entry(n2xx: 25, at: 4).merge("buckets" => [ 0, 0, 0, 0, 20, 20, 20, 20, 20, 25, 25, 25 ]) }, now: t0 + 60)
    r = row
    expect(RequestAggregate.count).to eq(1)
    expect(r.count_2xx).to eq(15)
    expect(r.duration_buckets).to eq([ 0, 0, 0, 0, 10, 0, 0, 0, 0, 5, 0, 0 ])
    expect(r.p95_ms).to eq(RequestAggregate.percentile_ms(r.duration_buckets, 0.95))
  end
end
