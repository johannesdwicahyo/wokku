# Emails team admins when an app's traffic alert opens or recovers.
class TrafficMailer < ApplicationMailer
  def alert(alert, event, recipients)
    ctx = Traffic::Notifier.context(alert, event == "app_traffic_recovered" ? :closed : :opened)
    @app = alert.app_record
    @ctx = ctx
    @body = Traffic::Message.body(event, ctx.except("monitor_url", "issues", "deploy_version"))
    @event = event
    key = event == "app_traffic_recovered" ? "#{event}_#{alert.kind}" : event
    mail(to: recipients, subject: t("traffic_mailer.subject.#{key}", app: @app.name))
  end
end
