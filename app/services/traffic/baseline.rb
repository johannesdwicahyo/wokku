# An app's normal p95 latency: merged histograms of the 7 days before `before`,
# skipping flagged buckets, buckets under 50 requests and alert periods.
# nil with under 24 h of history (the slow rule then uses fixed thresholds).
module Traffic
  module Baseline
    WINDOW = 7.days
    MIN_HISTORY = 24.hours
    MIN_REQUESTS = 50

    def self.p95_ms(app, before:)
      # Legacy rows carry only req_count; history starts at the first classified bucket.
      oldest = RequestAggregate.for_app(app).where("count_2xx + count_3xx + error_4xx + error_5xx > 0").minimum(:bucket_start)
      return nil if oldest.nil? || oldest > before - MIN_HISTORY

      rows = RequestAggregate.for_app(app)
        .where(bucket_start: (before - WINDOW)...before)
        .where("asleep_or_waking IS NOT TRUE AND gap IS NOT TRUE")
        .where("count_2xx + count_3xx + error_4xx + error_5xx >= ?", MIN_REQUESTS)
        .where(<<~SQL.squish)
          NOT EXISTS (SELECT 1 FROM app_traffic_alerts a
            WHERE a.app_record_id = request_aggregates.app_record_id
              AND request_aggregates.bucket_start + interval '#{RequestAggregate::BUCKET_SECONDS} seconds' > a.opened_at
              AND (a.closed_at IS NULL OR request_aggregates.bucket_start < a.closed_at))
        SQL
        .pluck(:duration_buckets)
      RequestAggregate.percentile_ms(RequestAggregate.merge(rows), 0.95)
    end
  end
end
