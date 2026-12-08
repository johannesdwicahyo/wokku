# Tears down restore copies past their 24 h expiry, plus copies a crashed
# RestoreCopyJob left in creating/error (expiry nil) for over 6 h.
# DatabaseProvisioner.destroy! unsets RESTORED_DATABASE_URL only where it
# still holds this copy's DSN, so a repointed var survives.
class RestoreCopyExpiryJob < ApplicationJob
  queue_as :backups

  STUCK_AFTER = 6.hours

  def perform
    expired = DatabaseService.restore_copies.where("restore_copy_expires_at < ?", Time.current).to_a
    stuck = DatabaseService.restore_copies.where(status: %i[creating error])
                           .where(restore_copy_expires_at: nil)
                           .where("created_at < ?", STUCK_AFTER.ago).to_a
    (expired + stuck).each { |copy| expire(copy, log: expired.include?(copy)) }
  end

  private

  def expire(copy, log:)
    team = copy.app_records.first&.team || copy.creator&.teams&.first
    meta = { name: copy.name, source_id: copy.restore_copy_source_id, service_type: copy.service_type }
    DatabaseProvisioner.destroy!(database_service: copy)
    Activity.log(user: copy.creator, team: team, action: "database.restore_copy_expired",
                 target: copy, metadata: meta) if log && team
  rescue => e
    Rails.logger.error("RestoreCopyExpiryJob: #{copy.id}: #{e.class}: #{e.message}")
    Sentry.capture_exception(e, extra: { database_service_id: copy.id }) if defined?(Sentry)
  end
end
