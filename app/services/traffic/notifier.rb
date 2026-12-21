# Sends a traffic alert transition: email to team admins plus the team's
# configured channels. Gated by servers.traffic_alerts_enabled (dry-run log
# when off) and app_records.traffic_alerts_enabled. Opening alerts are rate
# limited to one per kind per app per 6 hours; recoveries only follow a
# sent opening.
module Traffic
  class Notifier
    include Notifiable

    RATE_LIMIT = 6.hours
    DEPLOY_WINDOW = 30.minutes
    ERROR_LEAD = 10.minutes
    EVENTS = { "errors_high" => "app_errors_high", "slow" => "app_slow" }.freeze

    def self.call(alert, event) = new(alert, event).call

    def self.event_name(alert, event) = event == :closed ? "app_traffic_recovered" : EVENTS.fetch(alert.kind)

    def self.context(alert, event) = new(alert, event).context

    def initialize(alert, event)
      @alert = alert
      @event = event
      @app = alert.app_record
    end

    def call
      unless @app.server.traffic_alerts_enabled
        Rails.logger.info("traffic-alert dry-run: #{@alert.kind} #{@event == :closed ? 'close' : 'open'} #{@app.name}")
        return
      end
      return Rails.logger.debug("traffic-alert: notifications off for #{@app.name}") unless @app.traffic_alerts_enabled
      return unless allowed?

      name = self.class.event_name(@alert, @event)
      @alert.update!(notified_at: Time.current) if @event == :opened
      emails = @app.team.team_memberships.admin.includes(:user).map { |m| m.user.email }
      TrafficMailer.alert(@alert, name, emails).deliver_later if emails.any?
      fire_team_event(@app.team, name, context)
    end

    def context
      ctx = { "app_name" => @app.name, "app_id" => @app.id, "kind" => @alert.kind, "monitor_url" => url("monitor") }
      ctx.merge!(numbers)
      ctx["still_open"] = still_open if @event == :closed
      if (release = deploy_release)
        ctx.merge!("deploy_version" => release.version, "deploy_url" => url("releases"))
      end
      ctx["issues"] = issues.map { |i| { "title" => i.title, "url" => url("issues/#{i.id}") } }
      ctx.compact
    end

    private

    def allowed?
      if @event == :closed
        @alert.notified_at.present?
      else
        !AppTrafficAlert.where(app_record_id: @app.id, kind: @alert.kind).where.not(id: @alert.id)
          .where(notified_at: (Time.current - RATE_LIMIT)..).exists?
      end
    end

    def url(path) = "#{NotifyJob.base_url || 'https://wokku.cloud'}/dashboard/apps/#{@app.id}/#{path}"

    def numbers
      return recovered_numbers if @event == :closed
      t = @alert.trigger
      if @alert.kind == "errors_high"
        b = t["buckets"] || []
        n = b.sum { _1["error_5xx"] }
        { "errors_pct" => pct(n, b.sum { _1["total"] }), "errors_count" => n }
      else
        { "p95" => ms(Array(t["p95_ms"]).max), "baseline" => (t["baseline_ms"] && ms(t["baseline_ms"])) }
      end
    end

    def recovered_numbers
      rows = RequestAggregate.for_app(@app).where("bucket_start <= ?", Time.current - RequestAggregate::BUCKET_SECONDS.seconds)
        .recent.limit(20).to_a.reject { |r| r.asleep_or_waking || r.gap || r.total_classified.zero? }.first(2)
      return {} if rows.empty?
      p95 = RequestAggregate.percentile_ms(RequestAggregate.merge(rows.map(&:duration_buckets)), 0.95)
      { "errors_pct" => pct(rows.sum(&:error_5xx), rows.sum(&:total_classified)), "p95" => (p95 && ms(p95)) }
    end

    def still_open
      AppTrafficAlert.open.where(app_record_id: @app.id).where.not(kind: @alert.kind).order(:kind).pluck(:kind).presence
    end

    def pct(n, total) = "#{(total.zero? ? 0 : n * 100.0 / total).round(1)}%"

    def ms(v)
      return "> 10 s" if v >= RequestAggregate::INF_MS
      v < 1000 ? "#{v.round} ms" : "#{(v / 1000.0).round(1)} s"
    end

    def deploy_release
      Release.joins(:deploy).where(app_record_id: @app.id)
        .where(deploys: { finished_at: (@alert.opened_at - DEPLOY_WINDOW)..@alert.opened_at })
        .order("deploys.finished_at DESC").first
    end

    def issues
      ErrorIssue.where(app_record_id: @app.id, last_seen_at: (@alert.opened_at - ERROR_LEAD)..Time.current)
        .order(last_seen_at: :desc).limit(3)
    end
  end
end
