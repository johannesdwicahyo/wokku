# Converge after a data-folder change (API + dashboard). Never starts a
# stopped or sleeping app: those converge on the idle formation, the same
# way Apps::Lifecycle::Renamer does. detect: true passes the current image
# explicitly so Apps::VolumeDetector copies an image VOLUME's existing data
# into the named volume before it is mounted.
class ApplyStorageJob < ApplicationJob
  queue_as :default

  def perform(app_id, detect: false)
    app = AppRecord.find_by(id: app_id)
    return unless app

    idle = (app.stopped? || app.sleeping?) ? { formation: Lifecycle::Ops.stop_formation(app), allow_empty: true } : {}
    image = Lifecycle::Ops.current_image_ref(app) if detect
    Lifecycle::Ops.converge!(app, image_ref: image, **idle)
  rescue Lifecycle::Ops::NotDeployed
    # Folders set before the first deploy are saved; that deploy mounts them.
    Rails.logger.info("ApplyStorageJob skipped #{app_id}: not deployed yet")
  rescue StandardError => e
    Rails.logger.warn("ApplyStorageJob failed for #{app_id}: #{e.class}: #{e.message}")
    Sentry.capture_exception(e, extra: { app_id: app_id, action: "apply_storage" }) if defined?(Sentry)
  end
end
