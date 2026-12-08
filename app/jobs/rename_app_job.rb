# A rename that moves data folders (Apps::Lifecycle::Renamer#background?):
# the copy runs under a stopped stack and outlives the proxy's ~30 s window.
# The API validated the name and answered 202; the outcome lands in Activity.
# Never retried: a rename is not safe to replay from the middle.
class RenameAppJob < ApplicationJob
  queue_as :default

  def perform(app_id, new_name, user_id)
    app = AppRecord.find_by(id: app_id)
    return unless app

    user = User.find_by(id: user_id)
    old_name = app.name
    renamed = ::Apps::Lifecycle::Renamer.new(app).call!(new_name)
    Activity.log(user: user, team: renamed.team, action: "app.renamed", target: renamed,
                 metadata: { old_name: old_name, new_name: renamed.name })
  rescue StandardError => e
    Sentry.capture_exception(e, extra: { app_id: app_id, new_name: new_name }) if defined?(Sentry) && !e.is_a?(::Apps::Lifecycle::Error)
    Activity.log(user: user, team: app.team, action: "app.rename_failed", target: app,
                 metadata: { old_name: old_name, new_name: new_name, error: e.message }) if app
  end
end
