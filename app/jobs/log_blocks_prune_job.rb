# Nightly: drop log blocks (row + file) older than each app's retention, then
# sweep orphaned app directories and empty date directories.
class LogBlocksPruneJob < ApplicationJob
  queue_as :default

  def perform
    deleted = 0
    AppRecord.where(id: LogBlock.distinct.select(:app_record_id)).find_each do |app|
      cutoff = Wokku.config.log_retention_days_for(app).days.ago
      deleted += Logs::Store.prune_app!(app, cutoff)
    end
    Logs::Store.sweep!
    Rails.logger.info "LogBlocksPruneJob: deleted #{deleted} blocks"
    deleted
  end
end
