# The container of an app on the automatic check was killed for failing it
# outside any rollout (create, start, scale from 0, a wake past its final
# check): the check can't serve the app, so turn it off and restart without it.
class HealthCheckDeathFallbackJob < ApplicationJob
  queue_as :default

  # Live ops are rollouts: wokkud's unsuitable path decides those.
  def self.applies?(app)
    # crashed too: the status reconciler can flip it before the kill lands.
    (app.running? || app.crashed?) && app.health_check_fallback_eligible? && !app.lifecycle_ops.where(status: %i[pending claimed]).exists?
  end

  def perform(app_record_id)
    app = AppRecord.find_by(id: app_record_id)
    return unless app && self.class.applies?(app)

    Apps::HealthCheckFallback.call(app, reason: CrashEvent::UNHEALTHY_REASON)
    Lifecycle::Ops.converge!(app, restart: true)
  end
end
