class WakeAppJob < ApplicationJob
  queue_as :default

  def perform(app_record_id)
    app = AppRecord.find_by(id: app_record_id)
    # Only idle-slept free apps wake on a visit; a billing-suspended paid
    # app also sits at status: sleeping and must stay down.
    return unless app&.sleeping? && app.sleeping_tier?

    # An await-healthy chain is already running; a second wake would reset woke_at and converge again.
    return if app.woke_at && app.woke_at > WakeAwaitHealthyJob::TIMEOUT.ago

    # woke_at is stamped before the converge so "fresh heartbeat" compares control-plane clocks.
    now = Time.current
    previous_woke_at = app.woke_at
    app.update!(woke_at: now)

    # Converge back to the app's process_scales formation via wokkud.
    Lifecycle::Ops.converge!(app)
    if app.health_params_for_converge
      # Stay sleeping (router keeps the wake page) until the web task is healthy.
      WakeAwaitHealthyJob.perform_later(app.id, (now + WakeAwaitHealthyJob::TIMEOUT).iso8601)
    else
      app.update!(status: :running, last_request_at: now)
    end
  rescue Lifecycle::Ops::Failed, Lifecycle::Ops::Timeout, Lifecycle::Ops::Busy, Lifecycle::Ops::RunNotAllowed, ArgumentError => e
    # Failed wake: don't let the stamped woke_at block a retry via the early return.
    app.update_columns(woke_at: previous_woke_at) if app && now
    Rails.logger.error("WakeAppJob: Failed to wake #{app&.name}: #{e.class}: #{e.message}")
  end
end
