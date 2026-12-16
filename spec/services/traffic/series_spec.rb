# frozen_string_literal: true

require "rails_helper"

RSpec.describe Traffic::Series do
  let(:app) { create(:app_record) }

  def hist(i, n) = Array.new(12, 0).tap { _1[i] = n }

  it "returns 5-minute points for 24h" do
    t = RequestAggregate.bucket_for(1.hour.ago)
    create(:request_aggregate, app_record: app, bucket_start: t, count_2xx: 5, error_5xx: 1, duration_buckets: hist(3, 6))
    create(:request_aggregate, app_record: app, bucket_start: 2.days.ago)
    points = described_class.call(app, range: "24h")
    expect(points.size).to eq(1)
    expect(points.first).to include(t: t, count_2xx: 5, count_3xx: 0, error_4xx: 0, error_5xx: 1, asleep_or_waking: false, gap: false)
    expect(points.first[:p95_ms]).to be_between(25, 50)
  end

  it "groups 7d into hourly points with merged histograms" do
    hour = 2.days.ago.utc.beginning_of_hour
    create(:request_aggregate, app_record: app, bucket_start: hour, count_2xx: 1900, duration_buckets: hist(4, 1900))
    create(:request_aggregate, app_record: app, bucket_start: hour + 5.minutes, count_2xx: 100, p95_ms: 2000,
      duration_buckets: hist(8, 100), gap: true)
    create(:request_aggregate, app_record: app, bucket_start: hour + 1.hour, count_2xx: 3, duration_buckets: hist(0, 3))
    points = described_class.call(app, range: "7d")
    expect(points.size).to eq(2)
    expect(points.first).to include(t: hour, count_2xx: 2000, gap: true, asleep_or_waking: false, p95_ms: 100)
    expect(points.last).to include(t: hour + 1.hour, gap: false)
  end

  it "treats an unknown range as 24h" do
    expect(described_class.range("1y")).to eq("24h")
    expect(described_class.range("30d")).to eq("30d")
  end
end
