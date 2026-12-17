class WakeAppJob < ApplicationJob
  queue_as :default

  def perform(app_record_id)
    app = AppRecord.find_by(id: app_record_id)
    # Only idle-slept free apps wake on a visit; a billing-suspended paid
    # app also sits at status: sleeping and must stay down.
    return unless app&.sleeping? && app.sleeping_tier?

    # Converge back to the app's process_scales formation via wokkud.
    Lifecycle::Ops.converge!(app)
    now = Time.current
    if app.health_params_for_converge
      # Stay sleeping (router keeps the wake page) until the web task is healthy.
      app.update!(woke_at: now)
      WakeAwaitHealthyJob.perform_later(app.id, (now + WakeAwaitHealthyJob::TIMEOUT).iso8601)
    else
      app.update!(status: :running, last_request_at: now, woke_at: now)
    end
  rescue Lifecycle::Ops::Failed, Lifecycle::Ops::Timeout, Lifecycle::Ops::Busy, Lifecycle::Ops::RunNotAllowed, ArgumentError => e
    Rails.logger.error("WakeAppJob: Failed to wake #{app&.name}: #{e.class}: #{e.message}")
  end
end
