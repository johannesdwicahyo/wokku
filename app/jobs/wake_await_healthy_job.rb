# Holds a woken app at `sleeping` (router shows the wake page) until its web
# task is healthy; at the deadline it routes anyway. If the health check still
# hasn't passed FINAL_CHECK after waking, an auto-mode app falls back to no check.
class WakeAwaitHealthyJob < ApplicationJob
  queue_as :default

  TIMEOUT = 180.seconds
  # Docker start period 300 s + 3 x 30 s retries + 30 s margin.
  FINAL_CHECK = 420.seconds

  def perform(app_record_id, deadline_iso, final = false)
    app = AppRecord.find_by(id: app_record_id)
    return unless app
    return final_check(app) if final
    return unless app.sleeping? && app.sleeping_tier? && app.woke_at

    if web_healthy_since_wake?(app)
      app.update!(status: :running, last_request_at: Time.current)
    elsif Time.current < Time.iso8601(deadline_iso)
      self.class.set(wait: 3.seconds).perform_later(app_record_id, deadline_iso)
    else
      app.update!(status: :running, last_request_at: Time.current)
      self.class.set(wait_until: app.woke_at + FINAL_CHECK).perform_later(app_record_id, deadline_iso, true) if fallback_eligible?(app)
    end
  rescue Lifecycle::Ops::Failed, Lifecycle::Ops::Timeout, Lifecycle::Ops::Busy, Lifecycle::Ops::RunNotAllowed, ArgumentError => e
    Rails.logger.error("WakeAwaitHealthyJob: #{app&.name}: #{e.class}: #{e.message}")
  end

  private

  def fallback_eligible?(app)
    app.health_check_mode == "auto" && app.health_check_passed_at.nil? && app.health_check_fallback_at.nil?
  end

  def final_check(app)
    return unless fallback_eligible?(app)

    Apps::HealthCheckFallback.call(app, reason: "didn't answer its health check within 7 minutes of waking")
    Lifecycle::Ops.converge!(app, restart: true)
  end

  # The app had no web replicas while asleep, so any running web task in a
  # snapshot taken after woke_at is new. Both timestamps are control-plane clocks.
  def web_healthy_since_wake?(app)
    app.live_containers_at.present? && app.live_containers_at >= app.woke_at &&
      Array(app.live_containers).any? { |c| c["process"] == "web" && c["state"].to_s == "running" }
  end
end
