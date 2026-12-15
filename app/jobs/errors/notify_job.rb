# Emails team admins about new / regressed issues (one email per app per call).
class Errors::NotifyJob < ApplicationJob
  def perform(issue_ids, reason)
    ErrorIssue.where(id: issue_ids).where.not(status: :ignored).includes(:app_record).group_by(&:app_record).each do |app, issues|
      notify(app, issues, reason)
    end
  end

  private

  def notify(app, issues, reason)
    return unless app.errors_email_enabled

    cap = Wokku.config.error_limits_for(app)[:emails_per_day]
    # One email stamps all its issues with one shared time, so distinct stamps = emails sent.
    sent_today = app.error_issues.where(last_notified_at: Time.current.utc.beginning_of_day..).distinct.count(:last_notified_at)
    return if sent_today >= cap

    emails = app.team.team_memberships.admin.includes(:user).map { |m| m.user.email }
    return if emails.empty?

    now = Time.current
    ErrorsMailer.issue(issues, reason, emails).deliver_now
    ErrorIssue.where(id: issues.map(&:id)).update_all(last_notified_at: now)
  end
end
