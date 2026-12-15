module Dashboard
  # Wokkud errors: issue list, detail and status changes. Payloads are
  # team-private (policy: app's team only) and event text is untrusted —
  # views render it through ERB escaping only.
  class ErrorIssuesController < BaseController
    before_action :set_app
    before_action :load_releases

    PER_PAGE = 50

    def index
      authorize ErrorIssue.new(app_record: @app), :index?
      @status = params[:status].to_s.presence_in(%w[open resolved ignored all]) || "open"
      @since = params[:since_release].to_s == "all" ? nil : @current_release
      @ever_had_issues = @app.error_issues.exists?

      scope = @app.error_issues.includes(:first_release)
      scope = scope.where(status: @status) unless @status == "all"
      scope = scope.since_release(@since) if @since
      @page = [ params[:page].to_i, 1 ].max
      rows = scope.order(last_seen_at: :desc, id: :asc).offset((@page - 1) * PER_PAGE).limit(PER_PAGE + 1).to_a
      @has_next = rows.size > PER_PAGE
      @issues = rows.first(PER_PAGE)
      # ponytail: day rows are UTC dates, so "24h" = yesterday + today; exact hours need per-hour buckets.
      @recent_counts = ErrorIssueDay.where(error_issue_id: @issues.map(&:id), day: Date.yesterday..)
                                    .group(:error_issue_id).sum(:count)
      load_cap
    end

    def show
      authorize ErrorIssue.new(app_record: @app), :show?
      @issue = @app.error_issues.find(params[:id])
      @events = @issue.error_events.order(occurred_at: :desc).limit(10).to_a
      @event = @events.find { |e| e.id.to_s == params[:event].to_s } || @events.first
      @payload = begin
        @event&.payload_hash
      rescue StandardError
        nil
      end
      @payload = {} unless @payload.is_a?(Hash)
      @days = @issue.error_issue_days.where(day: 13.days.ago.to_date..Date.current).pluck(:day, :count).to_h
      @rollback_target = rollback_target
      load_cap
    end

    def update
      authorize ErrorIssue.new(app_record: @app), :update?
      @issue = @app.error_issues.find(params[:id])
      status = params[:status].to_s
      @issue.update!(status: status) if ErrorIssue.statuses.key?(status)
      redirect_back_or_to dashboard_app_error_issues_path(@app)
    end

    private

    def set_app
      @app = AppRecord.find(params[:app_id])
    end

    def load_releases
      @releases = @app.releases.includes(:deploy).order(version: :desc).limit(20).to_a
      @current_release = Organisms::AppHeaderComponent.current_release(@releases)
    end

    def load_cap
      limit = Wokku.config.error_limits_for(@app)[:monthly_events]
      count = @app.errors_month == Time.now.utc.strftime("%Y-%m") ? @app.errors_monthly_count : 0
      @cap_limit = limit
      @over_cap = count >= limit
      @over_cap_by = count - limit
    end

    # Newest earlier release the Releases page could roll back to; click-time
    # liveness is still checked by releases#rollback via RollbackArtifactResolver.
    def rollback_target
      first = @issue.first_release
      return unless first && @current_release
      return if first.version < @current_release.version - 1

      @releases.find do |r|
        r.version < first.version && r.version < @current_release.version && r.deploy&.succeeded? && RollbackArtifactResolver.recorded?(r.deploy)
      end
    end
  end
end
