# The automatic health check (mode auto) can't serve this app and it has
# never passed one: turn the check off for good, record why, and tell the
# team admins. The caller retries the converge, which then sends no check.
module Apps
  class HealthCheckFallback
    def self.call(app, reason:)
      app.update!(health_check_mode: "off", health_check_fallback_at: Time.current, health_check_fallback_reason: reason)
      Activity.log(user: app.creator, team: app.team, action: "app.health_check_fallback", target: app, metadata: { reason: reason })
      emails = app.team.team_memberships.admin.includes(:user).map { |m| m.user.email }
      HealthCheckMailer.fallback(app, emails).deliver_later if emails.any?
    end
  end
end
