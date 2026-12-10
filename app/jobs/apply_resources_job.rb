class ApplyResourcesJob < ApplicationJob
  queue_as :default

  # A transfer's converge must not be lost when the app is mid-deploy.
  # Out of attempts: clear the flag so the "Resizing…" banner can't wedge.
  retry_on Lifecycle::Ops::Busy, wait: 30.seconds, attempts: 5 do |job, _error|
    AppRecord.where(id: job.arguments.first, pending_action: "resize").update_all(pending_action: nil)
  end

  # Push per-process resources in one declarative stack.converge (converge
  # reads each process's allocation — Lifecycle::Ops.resources_for). No forced
  # restart: resources are part of each service's spec hash, so wokkud rolls
  # only the resized process (all 99 live services carry the hash, 2026-11-22).
  def perform(app_id)
    app = AppRecord.find_by(id: app_id)
    return unless app

    error = busy = nil
    begin
      # Never starts a stopped or sleeping app (transfer re-converges those too).
      idle = (app.stopped? || app.sleeping?) ? { formation: Lifecycle::Ops.stop_formation(app), allow_empty: true } : {}
      Lifecycle::Ops.converge!(app, **idle)
    rescue Lifecycle::Ops::Busy
      busy = true # keep pending_action; the retry will toast
      raise
    rescue StandardError => e
      error = e.message.to_s.lines.first&.strip.presence || e.class.name
      Rails.logger.warn "ApplyResourcesJob failed for #{app.name}: #{e.class}: #{error}"
    ensure
      resize = app.pending_action == "resize"
      app.update(pending_action: nil) if resize && !busy
    end

    # Other callers (ownership transfer) converge silently; only a resize toasts.
    return unless resize

    if error
      app.broadcast_action_toast(level: "error", message: "#{app.name} resize failed — #{error}")
    else
      app.broadcast_action_toast(level: "success", message: "#{app.name} resized.")
    end
  end
end
