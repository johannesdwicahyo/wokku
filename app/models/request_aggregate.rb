# Per-app 5-minute request buckets. req_count is written by
# Apps::VisitTracker from Caddy's per-host counters in the heartbeat and
# read by the monitor page and 24h request stats. The status-class counts
# and latency histogram columns are written by Apps::TrafficTracker.
#
# Unique on (app_record_id, bucket_start); the trackers upsert into it.
class RequestAggregate < ApplicationRecord
  belongs_to :app_record

  BUCKET_SECONDS = 5 * 60
  # Caddy's default histogram bounds (ms); duration_buckets has one extra +Inf slot.
  BOUNDS_MS = [ 5, 10, 25, 50, 100, 250, 500, 1000, 2500, 5000, 10_000 ].freeze
  INF_MS = 10_000

  scope :for_app, ->(app) { where(app_record_id: app.id) }
  scope :since,   ->(t)   { where("bucket_start >= ?", t) }
  scope :recent,  -> { order(bucket_start: :desc) }
  scope :asc_t,   -> { order(bucket_start: :asc) }

  def self.bucket_for(time)
    Time.at((time.to_i / BUCKET_SECONDS) * BUCKET_SECONDS).utc
  end

  # buckets: per-bucket (non-cumulative) counts, aligned to BOUNDS_MS + +Inf.
  # Linear interpolation inside the bucket; nil when empty; +Inf reports 10000.
  def self.percentile_ms(buckets, q)
    total = buckets.sum
    return nil if total.zero?
    target = q * total
    seen = 0
    buckets.each_with_index do |n, i|
      next if n.zero?
      if seen + n >= target
        return INF_MS if i >= BOUNDS_MS.size
        lo = i.zero? ? 0 : BOUNDS_MS[i - 1]
        return (lo + (BOUNDS_MS[i] - lo) * (target - seen) / n).round
      end
      seen += n
    end
    INF_MS
  end

  # rows: array of integer arrays (e.g. rows.map(&:duration_buckets)); shorter ones are zero-padded.
  def self.merge(rows)
    len = rows.map(&:size).max.to_i
    rows.each_with_object(Array.new(len, 0)) { |r, acc| r.each_with_index { |n, i| acc[i] += n } }
  end

  def total_classified
    count_2xx + count_3xx + error_4xx + error_5xx
  end

  def error_total
    error_4xx + error_5xx
  end

  def error_rate
    return 0.0 if total_classified.zero?
    error_total.to_f / total_classified
  end
end
