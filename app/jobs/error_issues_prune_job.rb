# Nightly: apply each app's retention to error events, issues and day rows,
# and drop the payload-less dedupe rows (pruned samples) after 24 hours.
# Deletes run in batches per app; payloads are never loaded.
class ErrorIssuesPruneJob < ApplicationJob
  queue_as :default

  BATCH = 5_000
  DEDUPE_WINDOW = 24.hours

  def perform
    AppRecord.where(id: ErrorIssue.distinct.select(:app_record_id)).find_each do |app|
      days = Wokku.config.error_limits_for(app)[:retention_days]
      unless days.is_a?(Integer) && days.positive?
        Rails.logger.warn "ErrorIssuesPruneJob: skipping #{app.id}, invalid retention #{days.inspect}"
        next
      end
      prune(app, days)
    rescue StandardError => e
      Rails.logger.warn "ErrorIssuesPruneJob: #{app.id} failed: #{e.class}: #{e.message}"
    end
  end

  private

  def prune(app, days)
    cutoff = days.days.ago
    batched(ErrorEvent.where(app_record_id: app.id, received_at: ...cutoff))
    batched(ErrorEvent.where(app_record_id: app.id, payload: nil, received_at: ...DEDUPE_WINDOW.ago))
    stale = ErrorIssue.where(app_record_id: app.id, last_seen_at: ...cutoff)
    batched(ErrorEvent.where(error_issue_id: stale.select(:id)))
    # Day rows have no primary key (can't batch) and are tiny: one row per issue per day.
    ErrorIssueDay.where(error_issue_id: stale.select(:id)).delete_all
    ErrorIssueDay.where(error_issue_id: ErrorIssue.where(app_record_id: app.id).select(:id), day: ...cutoff.to_date).delete_all
    batched(stale)
  end

  def batched(scope)
    scope.in_batches(of: BATCH, &:delete_all)
  end
end
