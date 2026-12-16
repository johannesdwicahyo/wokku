# Chart points for an app's request traffic: 5-minute points for 24h, hourly
# points (merged histograms, recomputed p50/p95) for 7d and 30d. Covers only
# the history that exists (retention may be shorter than the range).
module Traffic
  module Series
    RANGES = { "24h" => 24.hours, "7d" => 7.days, "30d" => 30.days }.freeze
    COUNTS = %i[count_2xx count_3xx error_4xx error_5xx].freeze

    def self.range(param) = RANGES.key?(param.to_s) ? param.to_s : "24h"

    def self.call(app, range:)
      range = self.range(range)
      rows = RequestAggregate.for_app(app).since(Time.current - RANGES[range]).asc_t.to_a
      groups = range == "24h" ? rows.map { [ _1 ] } : rows.chunk_while { |a, b| a.bucket_start.beginning_of_hour == b.bucket_start.beginning_of_hour }
      groups.map { |g| point(g, hourly: range != "24h") }
    end

    # Window percentile from merged histograms; legacy rows without a
    # histogram fall back to the max of their stored per-bucket value.
    def self.percentile(rows, q)
      RequestAggregate.percentile_ms(RequestAggregate.merge(rows.map(&:duration_buckets)), q) ||
        rows.map { q >= 0.95 ? _1.p95_ms : _1.p50_ms }.compact.max
    end

    def self.point(rows, hourly:)
      t = rows.first.bucket_start
      { t: hourly ? t.beginning_of_hour : t }
        .merge(COUNTS.to_h { [ _1, rows.sum(&_1) ] })
        .merge(p50_ms: percentile(rows, 0.5), p95_ms: percentile(rows, 0.95),
               asleep_or_waking: rows.any?(&:asleep_or_waking), gap: rows.any?(&:gap))
    end
  end
end
