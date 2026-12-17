# Tells team admins the automatic health check was turned off for an app.
class HealthCheckMailer < ApplicationMailer
  def fallback(app, recipients)
    @app = app
    @url = "#{NotifyJob.base_url || 'https://wokku.cloud'}/dashboard/apps/#{app.id}/releases#health-check"
    mail(to: recipients, subject: "Health check turned off for #{app.name}")
  end
end
