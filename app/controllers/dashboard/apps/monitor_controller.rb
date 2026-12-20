module Dashboard
  module Apps
    # Per-app HTTP-request monitor page at /dashboard/apps/:app_id/monitor.
    # Reads RequestAggregate rows (5-min buckets) populated from the host
    # heartbeat; ?range=24h|7d|30d picks the window (unknown → 24h).
    class MonitorController < BaseController
      before_action :set_app

      def show
        authorize @app, :show?

        @range = Traffic::Series.range(params[:range])
        @window = Traffic::Series::RANGES.fetch(@range)
        @since = Time.current - @window
        @buckets = RequestAggregate.for_app(@app).since(@since).asc_t.to_a
        @latest  = @buckets.last
        @series = Traffic::Series.call(@app, range: @range)
        @alerts = @app.app_traffic_alerts.where("closed_at IS NULL OR closed_at > ?", @since).order(:opened_at).to_a
        @open_alerts = @alerts.select { _1.closed_at.nil? }
        @deploys = Release.joins(:deploy).where(app_record_id: @app.id, deploys: { finished_at: @since.. })
                          .pluck("deploys.finished_at", :version)
        @recent_slow = RequestSample.for_app(@app).since(1.hour.ago)
                                     .where.not(response_time_ms: nil)
                                     .slow.limit(10)

        @totals = compute_totals(@buckets)
      end

      private

      def set_app
        @app = AppRecord.lookup!(params[:app_id])
      end

      def compute_totals(buckets)
        return default_totals if buckets.empty?

        req_count = buckets.sum(&:req_count)
        err_4xx   = buckets.sum(&:error_4xx)
        err_5xx   = buckets.sum(&:error_5xx)
        rpm = (req_count.to_f / (@window / 60)).round(1)
        # Classified counts come from the same tracker as the error counts.
        classified = buckets.sum(&:total_classified)

        {
          req_count: req_count,
          rpm: rpm,
          p95_ms: Traffic::Series.percentile(buckets, 0.95),
          error_rate: classified.zero? ? 0.0 : (err_4xx + err_5xx).to_f / classified,
          error_4xx: err_4xx,
          error_5xx: err_5xx
        }
      end

      def default_totals
        { req_count: 0, rpm: 0.0, p95_ms: nil, error_rate: 0.0, error_4xx: 0, error_5xx: 0 }
      end
    end
  end
end
