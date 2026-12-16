# Cross-app traffic ranking for the operator board: one row per app with
# requests in the last 15 minutes or an open traffic alert. Counts and
# timings only (no URLs, hosts, headers or paths).
module Traffic
  module Board
    WINDOW = 15.minutes

    def self.call(limit: 200)
      rows = RequestAggregate.since(Time.current - WINDOW).group_by(&:app_record_id)
      alerts = AppTrafficAlert.open.order(:opened_at).group_by(&:app_record_id).transform_values(&:first)
      apps = AppRecord.where(id: rows.keys | alerts.keys).includes(:team, :server)
      apps.map { |app| row(app, rows.fetch(app.id, []), alerts[app.id]) }
        .sort_by { |r| [ r[:open_alert] ? 0 : 1, -r[:pct_5xx_15m], ratio(r) ? -ratio(r) : Float::INFINITY ] }
        .first(limit)
    end

    def self.row(app, rows, alert)
      total = rows.sum(&:total_classified)
      {
        app_id: app.id, app: app.name, team: app.team&.name, server: app.server&.name,
        req_15m: total,
        pct_5xx_15m: total.zero? ? 0.0 : (rows.sum(&:error_5xx) * 100.0 / total).round(1),
        p95_ms: rows.any? ? Series.percentile(rows, 0.95) : nil,
        baseline_p95_ms: Baseline.p95_ms(app, before: Time.current),
        open_alert: alert && { kind: alert.kind, since: alert.opened_at },
        status: app.status
      }
    end

    def self.ratio(r) = r[:p95_ms] && r[:baseline_p95_ms]&.positive? ? r[:p95_ms].fdiv(r[:baseline_p95_ms]) : nil
  end
end
