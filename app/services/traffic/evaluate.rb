# Opens and closes an app's traffic alerts from its last hour of closed
# 5-minute buckets. A streak is the 2 newest non-ignored buckets (per rule);
# ignored buckets neither extend nor break it. Idempotent: re-running on the
# same data makes no new transitions. Never creates Incident rows.
module Traffic
  class Evaluate
    BUCKET = RequestAggregate::BUCKET_SECONDS.seconds
    LOOKBACK = 12 # buckets
    ERRORS_MIN_5XX = 20
    ERRORS_MIN_RATE = 0.05
    SLOW_MIN_REQUESTS = 50
    SLOW_FACTOR_OPEN = 3
    SLOW_FACTOR_CLOSE = 2
    SLOW_FLOOR_MS = 1000
    NO_BASELINE_OPEN_MS = 3000
    NO_BASELINE_CLOSE_MS = 2000

    def self.call(app, now:) = new(app, now).call

    def initialize(app, now)
      @app = app
      @now = now
    end

    # => [[AppTrafficAlert, :opened | :closed], ...]
    def call
      rows = RequestAggregate.for_app(@app)
        .where(bucket_start: (@now - BUCKET * (LOOKBACK + 1) + 1.second)..(@now - BUCKET))
        .recent.to_a
        .reject { |r| r.asleep_or_waking || r.gap || r.total_classified.zero? }
      [ errors(rows), slow(rows) ].compact
    end

    private

    def errors(rows)
      streak = rows.first(2)
      return if streak.size < 2
      bad = ->(r) { r.error_5xx >= ERRORS_MIN_5XX && r.error_5xx.to_f / r.total_classified >= ERRORS_MIN_RATE }
      transition("errors_high", streak, open: streak.all?(&bad), close: streak.none?(&bad)) do
        { "buckets" => streak.map { |r| { "error_5xx" => r.error_5xx, "total" => r.total_classified,
                                          "rate" => (r.error_5xx.to_f / r.total_classified).round(4) } } }
      end
    end

    def slow(rows)
      streak = rows.select { |r| r.total_classified >= SLOW_MIN_REQUESTS && r.p95_ms }.first(2)
      return if streak.size < 2
      baseline = Baseline.p95_ms(@app, before: streak.last.bucket_start)
      p95s = streak.map(&:p95_ms)
      open_at, close_under =
        if baseline then [ [ SLOW_FACTOR_OPEN * baseline, SLOW_FLOOR_MS ].max, SLOW_FACTOR_CLOSE * baseline ]
        else [ NO_BASELINE_OPEN_MS, NO_BASELINE_CLOSE_MS ]
        end
      transition("slow", streak, open: p95s.all? { _1 >= open_at }, close: p95s.all? { _1 < close_under }) do
        { "p95_ms" => p95s, "baseline_ms" => baseline }
      end
    end

    def transition(kind, streak, open:, close:)
      at = streak.first.bucket_start + BUCKET
      alert = AppTrafficAlert.open_for(@app, kind)
      if alert.nil? && open
        [ AppTrafficAlert.create!(app_record: @app, kind: kind, opened_at: at, trigger: yield), :opened ]
      elsif alert && close
        # Conditional: an overlapping run may have closed it already (no double "recovered").
        return unless AppTrafficAlert.where(id: alert.id, closed_at: nil).update_all(closed_at: at, updated_at: Time.current) == 1
        [ alert.reload, :closed ]
      end
    rescue ActiveRecord::RecordNotUnique
      nil # another run opened it first
    end
  end
end
