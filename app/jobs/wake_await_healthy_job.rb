# Holds a woken app at `sleeping` (router shows the wake page) until its web
# task is healthy; at the deadline it routes anyway, and falls back to no
# health check if the task kept dying and the check never passed.
class WakeAwaitHealthyJob < ApplicationJob
  queue_as :default

  TIMEOUT = 180.seconds

  def perform(app_record_id, deadline_iso)
    app = AppRecord.find_by(id: app_record_id)
    return unless app&.sleeping? && app.sleeping_tier? && app.woke_at

    if web_healthy_since?(app, app.woke_at)
      app.update!(status: :running, last_request_at: Time.current)
    elsif Time.current < Time.iso8601(deadline_iso)
      self.class.set(wait: 3.seconds).perform_later(app_record_id, deadline_iso)
    else
      restarted = restarted_since?(app, app.woke_at)
      app.update!(status: :running, last_request_at: Time.current)
      return unless restarted && app.health_check_mode == "auto" && app.health_check_passed_at.nil? && app.health_check_fallback_at.nil?

      Apps::HealthCheckFallback.call(app, reason: "didn't answer within #{TIMEOUT.to_i} s after waking")
      Lifecycle::Ops.converge!(app, restart: true)
    end
  rescue Lifecycle::Ops::Failed, Lifecycle::Ops::Timeout, Lifecycle::Ops::Busy, Lifecycle::Ops::RunNotAllowed, ArgumentError => e
    Rails.logger.error("WakeAwaitHealthyJob: #{app&.name}: #{e.class}: #{e.message}")
  end

  private

  def web_tasks(app) = Array(app.live_containers).select { |c| c["process"] == "web" }

  def web_healthy_since?(app, since)
    web_tasks(app).any? { |c| c["state"].to_s == "running" && c["started_at"].present? && Time.zone.parse(c["started_at"].to_s) >= since }
  end

  def restarted_since?(app, since)
    web_tasks(app).any? { |c| c["exit_code"].to_i != 0 } ||
      CrashEvent.where(app_record_id: app.id, exited_at: since..).exists?
  end
end
