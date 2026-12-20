require "rails_helper"

RSpec.describe Api::V1::Serializers::AppMonitor do
  let(:app) { app_records(:one) }

  describe "#call" do
    it "returns an empty shape when there are no aggregates" do
      result = described_class.new(app).call
      expect(result).to include(
        app_id: app.id,
        window_seconds: 86400,
        buckets: [],
        recent_slow: []
      )
      expect(result[:totals]).to include(req_count: 0, rpm: 0.0, p95_ms: nil, error_rate: 0.0)
    end

    it "computes totals across aggregate buckets" do
      RequestAggregate.create!(app_record: app, bucket_start: 5.minutes.ago,
        req_count: 100, count_2xx: 97, p50_ms: 30, p95_ms: 120, error_4xx: 2, error_5xx: 1, bytes_sent_total: 50_000)
      RequestAggregate.create!(app_record: app, bucket_start: 10.minutes.ago,
        req_count: 200, count_2xx: 95, p50_ms: 25, p95_ms: 180, error_4xx: 5, error_5xx: 0, bytes_sent_total: 80_000)

      result = described_class.new(app).call

      expect(result[:totals][:req_count]).to eq(300)
      expect(result[:totals][:p95_ms]).to eq(180) # max of bucket p95s
      expect(result[:totals][:error_4xx]).to eq(7)
      expect(result[:totals][:error_5xx]).to eq(1)
      expect(result[:totals][:error_rate]).to be_within(0.0001).of(8.0 / 200.0) # classified requests, the same source as the error counts
      expect(result[:totals][:rpm]).to eq((300.0 / (86400.0 / 60)).round(2))
      expect(result[:buckets].size).to eq(2)
    end

    it "keeps the old keys and adds range, series, open alerts and the alerts flag" do
      create(:request_aggregate, app_record: app, bucket_start: RequestAggregate.bucket_for(10.minutes.ago), count_2xx: 4)
      alert = create(:app_traffic_alert, app_record: app, kind: "slow", opened_at: 5.minutes.ago, trigger: { "p95_ms" => [ 4000 ] })
      create(:app_traffic_alert, app_record: app, opened_at: 2.hours.ago, closed_at: 1.hour.ago)

      result = described_class.new(app, range: "7d").call
      expect(result.keys).to include(:app_id, :window_seconds, :totals, :buckets, :recent_slow,
        :range, :series, :open_alerts, :traffic_alerts_enabled)
      expect(result[:range]).to eq("7d")
      expect(result[:series].first).to include(:t, :count_2xx, :count_3xx, :error_4xx, :error_5xx, :p50_ms, :p95_ms, :asleep_or_waking, :gap)
      expect(result[:open_alerts]).to eq([ { kind: "slow", opened_at: alert.opened_at, trigger: { "p95_ms" => [ 4000 ] } } ])
      expect(result[:traffic_alerts_enabled]).to be(true)
      expect(described_class.new(app).call[:range]).to eq("24h")
    end

    it "computes window p95 from merged histograms, not the max bucket p95" do
      fast = Array.new(12, 0).tap { _1[4] = 1900 }  # 50-100 ms
      slow = Array.new(12, 0).tap { _1[8] = 100 }   # 1-2.5 s
      create(:request_aggregate, app_record: app, bucket_start: RequestAggregate.bucket_for(10.minutes.ago),
        req_count: 1900, count_2xx: 1900, p95_ms: 100, duration_buckets: fast)
      create(:request_aggregate, app_record: app, bucket_start: RequestAggregate.bucket_for(20.minutes.ago),
        req_count: 100, count_2xx: 100, p95_ms: 2000, duration_buckets: slow)
      expect(described_class.new(app).call[:totals][:p95_ms]).to eq(100)
    end

    it "includes up to 10 recent slow samples from the last hour" do
      15.times do |i|
        RequestSample.create!(server: app.server, app_record: app, ts: i.minutes.ago,
          method: "GET", path: "/slow/#{i}", status: 200, response_time_ms: 1500 + i,
          bytes_sent: 100, remote_addr: "1.2.3.4")
      end
      RequestSample.create!(server: app.server, app_record: app, ts: 2.hours.ago,
        method: "GET", path: "/old", status: 200, response_time_ms: 9999,
        bytes_sent: 100, remote_addr: "1.2.3.4")

      result = described_class.new(app).call
      expect(result[:recent_slow].size).to eq(10)
      expect(result[:recent_slow].map { |s| s[:path] }).not_to include("/old")
      expect(result[:recent_slow].first).to include(:ts, :method, :path, :status, :response_time_ms)
    end
  end
end
