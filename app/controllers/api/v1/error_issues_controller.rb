module Api
  module V1
    # wokkud errors. Payloads are team-private: reads need team membership
    # (viewers included), status changes need member+ (ErrorIssuePolicy).
    class ErrorIssuesController < BaseController
      PER_PAGE = 100

      def index
        app = policy_scope(AppRecord).lookup!(params[:app_id])
        authorize ErrorIssue.new(app_record: app), :index?
        scope = app.error_issues.includes(:first_release)

        if params[:status].present?
          return invalid_status unless ErrorIssue.statuses.key?(params[:status].to_s)
          scope = scope.where(status: params[:status])
        end
        scope = scope.since_release(app.releases.find_by!(version: params[:since_release].to_i)) if params[:since_release].present?

        issues = scope.order(last_seen_at: :desc, id: :asc).limit(PER_PAGE).to_a
        # ponytail: day rows are UTC dates, so "24h" = yesterday + today (same as the dashboard).
        counts = ErrorIssueDay.where(error_issue_id: issues.map(&:id), day: Date.yesterday..)
                              .group(:error_issue_id).sum(:count)
        render json: issues.map { |i| payload(i, counts[i.id] || 0) }
      end

      def show
        issue = find_issue
        authorize issue
        render json: payload(issue, recent_count(issue)).merge("latest_event" => issue.payload_sample)
      end

      def update
        issue = find_issue
        authorize issue
        status = params[:status].to_s
        return invalid_status unless ErrorIssue.statuses.key?(status)

        issue.update!(status: status, resolved_at: (Time.current if status == "resolved"))
        render json: payload(issue, recent_count(issue))
      end

      private

      def find_issue
        ErrorIssue.where(app_record_id: policy_scope(AppRecord).select(:id)).find(params[:id])
      end

      def invalid_status
        render_api_error(:validation_failed, message: "status must be one of #{ErrorIssue.statuses.keys.join(", ")}")
      end

      def recent_count(issue)
        issue.error_issue_days.where(day: Date.yesterday..).sum(:count)
      end

      def payload(issue, count_24h)
        issue.slice(:id, :title, :culprit, :level, :status, :event_count, :first_seen_at, :last_seen_at)
             .merge("count_24h" => count_24h, "first_release" => issue.first_release&.version)
      end
    end
  end
end
