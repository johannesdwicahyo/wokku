# Provisions a fresh dedicated database container for an app with no shared
# tenant to migrate: MySQL/Mongo always, postgres/redis/mariadb when the app
# has no shared one (DatabaseServiceUpgrade routes here and links the app).
#
#   1. provision via DatabaseProvisioner#provision_existing! (the same path
#      `databases:create` uses: right image incl. pgvector, the engine's
#      application DB, DSN, <ENGINE>_URL on the app)
#   2. point the engine's primary URL key at it (DATABASE_URL / REDIS_URL)
#   3. restart the app (skipped when it was never deployed)
#   4. mark the row :running
#
# Retries OFF — half-provisioned container shouldn't replay automatically.
class CreateDedicatedDatabaseJob < ApplicationJob
  queue_as :default
  retry_on StandardError, attempts: 1

  # The env var the app reads for each engine.
  PRIMARY_ENV = {
    "postgres" => "DATABASE_URL", "mysql" => "DATABASE_URL", "mariadb" => "DATABASE_URL",
    "mongodb" => "DATABASE_URL", "redis" => "REDIS_URL"
  }.freeze

  def perform(dedicated_db_id)
    dedicated = DatabaseService.find(dedicated_db_id)
    app       = first_app_for_dedicated(dedicated)
    env_key   = PRIMARY_ENV.fetch(dedicated.service_type)

    begin
      DatabaseProvisioner
        .new(app: app, service_type: dedicated.service_type, tier: dedicated.tier_name,
             name: dedicated.name, server: dedicated.server, creator: dedicated.creator)
        .provision_existing!(dedicated)
      dedicated.update!(status: :upgrading_cutover)

      Apps::EnvWriter.set(app, { env_key => dedicated.dsn })
      Apps::Restarter.restart(app)

      dedicated.update!(status: :running)

      Activity.log(
        user: app.creator, team: app.team,
        action: "addons.dedicated_db.created",
        target: app,
        metadata: { engine: dedicated.service_type, dedicated_id: dedicated.id }
      )
    rescue => e
      rollback!(dedicated, app, e)
      raise
    end
  end

  private

  # DatabaseServiceUpgrade links the app before enqueueing (record-first).
  def first_app_for_dedicated(dedicated)
    AppDatabase.where(database_service: dedicated).first&.app_record \
      || raise(UpgradeError::ProvisioningFailed, "no app linked to dedicated #{dedicated.id}")
  end

  def rollback!(dedicated, app, error)
    # Don't leave the app pointing at a container that's about to go.
    if dedicated.dsn.present?
      # value is encrypted (non-deterministic): compare in Ruby, not SQL.
      stale = app.env_vars.select { |v| v.value == dedicated.dsn }.map(&:key)
      Apps::EnvWriter.unset(app, *stale) if stale.any?
    end
    # Canonical managed teardown — mirrors DatabaseProvisioner.destroy!'s
    # wokkud stanza. The container may never have been created (provision op
    # failed); wokkud reports that as a Failed op we log and move past.
    begin
      Services::Ops.issue_and_wait!(service: dedicated, kind: "service.destroy", params: { force: true })
    rescue StandardError => e
      Rails.logger.warn "CreateDedicatedDatabaseJob rollback: wokkud destroy failed (may already be gone): #{e.message}"
    end
    dedicated.destroy!
    Sentry.capture_exception(error, extra: { dedicated_id: dedicated.id }) if defined?(Sentry)
  end
end
