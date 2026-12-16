# frozen_string_literal: true

require "rails_helper"

RSpec.describe Traffic::Board do
  let(:keys) { %i[app_id app team server req_15m pct_5xx_15m p95_ms baseline_p95_ms open_alert status] }

  def traffic(app, ok:, err: 0, hist_i: 3)
    create(:request_aggregate, app_record: app, bucket_start: RequestAggregate.bucket_for(5.minutes.ago),
      count_2xx: ok, error_5xx: err, duration_buckets: Array.new(12, 0).tap { _1[hist_i] = ok + err })
  end

  it "lists apps with recent traffic or an open alert, exposing only counts and timings" do
    busy = create(:app_record, name: "busy")
    traffic(busy, ok: 90, err: 10)
    create(:request_aggregate, app_record: create(:app_record), bucket_start: 1.hour.ago, count_2xx: 50)
    alerted = create(:app_record)
    create(:app_traffic_alert, app_record: alerted, kind: "slow", opened_at: 1.hour.ago)

    rows = described_class.call
    expect(rows.map { _1[:app_id] }).to contain_exactly(busy.id, alerted.id)
    rows.each { expect(_1.keys).to match_array(keys) }
    row = rows.find { _1[:app_id] == busy.id }
    expect(row).to include(app: "busy", team: busy.team.name, server: busy.server.name, req_15m: 100,
      pct_5xx_15m: 10.0, status: "running", open_alert: nil)
    expect(rows.first[:open_alert]).to include(kind: "slow", since: kind_of(Time))
    expect(rows.to_s).not_to match(%r{https?://|/dashboard|path|header|host}i)
  end

  it "sorts by open alert, then 5xx %, then p95/baseline ratio" do
    alerted = create(:app_record).tap { traffic(_1, ok: 100) }
    create(:app_traffic_alert, app_record: alerted, opened_at: 10.minutes.ago)
    errors = create(:app_record).tap { traffic(_1, ok: 80, err: 20) }
    slow = create(:app_record).tap { traffic(_1, ok: 100, hist_i: 8) }      # p95 ~ 2400 ms
    steady = create(:app_record).tap { traffic(_1, ok: 100, hist_i: 8) }    # same p95, bigger baseline
    nobase = create(:app_record).tap { traffic(_1, ok: 100, hist_i: 9) }
    allow(Traffic::Baseline).to receive(:p95_ms) do |app, before:|
      { slow.id => 100, steady.id => 2000 }[app.id]
    end

    expect(described_class.call.map { _1[:app_id] }).to eq([ alerted.id, errors.id, slow.id, steady.id, nobase.id ])
  end

  it "honours the limit" do
    3.times { traffic(create(:app_record), ok: 1) }
    expect(described_class.call(limit: 2).size).to eq(2)
  end
end
