require "rails_helper"

RSpec.describe Traffic::Baseline do
  let(:app) { create(:app_record) }
  let(:before_t) { Time.utc(2026, 12, 16, 11, 50) }
  let(:fast) { [ 0, 0, 0, 100, 0, 0, 0, 0, 0, 0, 0, 0 ] }  # all in 25-50 ms -> p95 49
  let(:slow) { [ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 100, 0 ] } # all in 5-10 s

  def bucket(at, hist, total: 100, **attrs)
    create(:request_aggregate, app_record: app, bucket_start: at, count_2xx: total, duration_buckets: hist, **attrs)
  end

  def p95 = described_class.p95_ms(app, before: before_t)

  it "is nil with under 24 h of history" do
    bucket(before_t - 23.hours, fast)
    expect(p95).to be_nil
  end

  it "ignores legacy req_count-only rows when measuring history" do
    create(:request_aggregate, app_record: app, bucket_start: before_t - 3.days, req_count: 500)
    bucket(before_t - 2.hours, fast)
    expect(p95).to be_nil
  end

  it "is nil when no bucket qualifies" do
    bucket(before_t - 2.days, fast, asleep_or_waking: true)
    expect(p95).to be_nil
  end

  it "merges histograms over the previous 7 days" do
    bucket(before_t - 2.days, fast)
    bucket(before_t - 8.days, slow)  # outside the window
    bucket(before_t, slow)           # not before `before`
    expect(p95).to eq(49)
  end

  it "skips flagged, low-traffic and alert-period buckets" do
    bucket(before_t - 2.days, fast)
    bucket(before_t - 2.days + 5.minutes, slow, asleep_or_waking: true)
    bucket(before_t - 2.days + 10.minutes, slow, gap: true)
    bucket(before_t - 2.days + 15.minutes, slow, total: 49)
    bucket(before_t - 1.day, slow)
    create(:app_traffic_alert, app_record: app, kind: "errors_high",
           opened_at: before_t - 1.day + 2.minutes, closed_at: before_t - 1.day + 20.minutes)
    bucket(before_t - 3.hours, slow)
    create(:app_traffic_alert, app_record: app, kind: "slow", opened_at: before_t - 3.hours)
    expect(p95).to eq(49)
  end
end
