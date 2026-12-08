# Restores a backup into a temporary, free, 24 h copy database and exposes it
# to the source's app as RESTORED_DATABASE_URL (DATABASE_URL is never touched).
# Never retried: on any failure the half-built copy is torn down.
class RestoreCopyJob < ApplicationJob
  queue_as :backups

  ENV_KEY = "RESTORED_DATABASE_URL".freeze
  FAILURE_TEXT = "The restore did not complete. Retry, or contact support.".freeze

  def perform(copy_id, backup_id, user_id)
    copy = DatabaseService.find_by(id: copy_id)
    backup = Backup.find_by(id: backup_id)
    return unless copy && backup

    source = backup.database_service
    app = source.app_records.first
    user = User.find_by(id: user_id)
    begin
      image = source_image(source)
      DatabaseProvisioner.new(app: nil, service_type: copy.service_type, tier: "basic",
                              server: copy.server, creator: user)
                         .provision_existing!(copy, image: image, timeout: DatabaseService::RESTORE_COPY_OP_TIMEOUT)
      RestoreService.new(backup, target: copy).perform!
      AppDatabase.create!(app_record: app, database_service: copy, alias_name: "RESTORED")
      Apps::EnvWriter.set(app, ENV_KEY => env_url(copy))
      expires = DatabaseService::RESTORE_COPY_TTL.from_now
      copy.update!(status: :running, restore_copy_expires_at: expires)
      log(app, user, "database.restore_copy_ready", copy,
          source_name: source.name, backup_id: backup.id, expires_at: expires.iso8601)
    rescue => e
      Rails.logger.error("RestoreCopyJob: #{copy_id}: #{e.class}: #{e.message}")
      Sentry.capture_exception(e, extra: { copy_id: copy_id, backup_id: backup_id }) if defined?(Sentry)
      cleanup(copy, app)
      log(app, user, "database.restore_copy_failed", copy, source_name: source.name,
          backup_id: backup_id, error: FAILURE_TEXT)
    end
  end

  private

  # The live container's own image, so the dump meets a compatible engine.
  def source_image(source)
    Hosts::Ssh.new(source.server)
              .run_raw("docker inspect -f '{{.Config.Image}}' #{Shellwords.escape(source.container_name)}", timeout: 30)
              .to_s.strip
  end

  def env_url(copy)
    %w[mysql mariadb].include?(copy.service_type) ? DatabaseProvisioner.mysql2_url(copy.dsn) : copy.dsn
  end

  def cleanup(copy, app)
    destroy_timed_out = false
    begin
      Services::Ops.issue_and_wait!(service: copy, kind: "service.destroy", params: { force: true })
    rescue Services::Ops::Timeout => e
      # The container may still be alive: keep the row (error, no expiry) so
      # the expiry sweep retries the destroy instead of orphaning it.
      destroy_timed_out = true
      Rails.logger.warn("RestoreCopyJob: wokkud destroy timed out for #{copy.id}: #{e.message}")
    rescue StandardError => e
      Rails.logger.warn("RestoreCopyJob: wokkud destroy failed (may never have been created): #{e.message}")
    end
    if app && copy.dsn.present?
      mine = [ copy.dsn, DatabaseProvisioner.mysql2_url(copy.dsn) ]
      row = app.env_vars.find_by(key: ENV_KEY)
      row.destroy if row && mine.include?(row.value) # encrypted: compare in Ruby
    end
    copy.app_databases.destroy_all
    destroy_timed_out ? copy.update_columns(status: DatabaseService.statuses[:error]) : copy.destroy
  rescue => e
    Rails.logger.error("RestoreCopyJob: cleanup failed for #{copy.id}: #{e.message}")
  end

  def log(app, user, action, copy, metadata)
    team = app&.team || user&.teams&.first
    return unless team
    Activity.log(user: user, team: team, action: action, target: copy,
                 metadata: metadata.merge(service_type: copy.service_type, name: copy.name))
  end
end
