# Nightly: drop log blocks (row + file) older than each app's retention, then
# sweep orphaned app directories and empty date directories.
class LogBlocksPruneJob < ApplicationJob
  queue_as :default

  def perform
    deleted = 0
    AppRecord.where(id: LogBlock.distinct.select(:app_record_id)).find_each do |app|
      days = Wokku.config.log_retention_days_for!(app) # strict: never delete on a fallback guess
      unless days.is_a?(Integer) && days.positive?
        Rails.logger.warn "LogBlocksPruneJob: skipping #{app.id}, invalid retention #{days.inspect}"
        next
      end
      deleted += Logs::Store.prune_app!(app, days.days.ago)
    rescue StandardError => e
      Rails.logger.warn "LogBlocksPruneJob: #{app.id} failed: #{e.class}: #{e.message}"
    end
    Logs::Store.sweep!
    Rails.logger.info "LogBlocksPruneJob: deleted #{deleted} blocks"
    deleted
  end
end
