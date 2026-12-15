# Emails team admins about new / regressed error issues for one app.
# All issues passed in belong to the same app. Event text is untrusted:
# only ever rendered through ERB escaping.
class ErrorsMailer < ApplicationMailer
  def issue(issues, reason, recipients)
    @issues = Array(issues)
    @reason = reason.to_s
    @app = @issues.first.app_record
    @settings_url = edit_dashboard_app_url(@app)
    @links = @issues.to_h { |i| [ i.id, issue_links(i) ] }

    mail(to: recipients, subject: subject_for)
  end

  private

  def subject_for
    first = @issues.first
    if @reason == "regressed"
      t("errors_mailer.subject.regressed", app: @app.name, title: first.title)
    elsif @issues.size > 1
      t("errors_mailer.subject.many", app: @app.name, count: @issues.size)
    else
      t("errors_mailer.subject.new", app: @app.name, title: first.title)
    end
  end

  # One place for link building so the real issue route can replace the
  # path segment once the dashboard issue pages exist.
  def issue_links(issue)
    at = issue.error_events.maximum(:occurred_at) || issue.last_seen_at || Time.current
    {
      issue: "#{dashboard_app_url(@app)}/issues/#{issue.id}",
      logs: dashboard_app_logs_url(@app, since: (at - 2.minutes).utc.iso8601, until: (at + 2.minutes).utc.iso8601)
    }
  end
end
