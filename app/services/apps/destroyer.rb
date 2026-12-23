module Apps
  # Canonical app teardown (2026-07-28 design: docs/superpowers/specs/
  # 2026-07-28-apps-destroyer-design.md). Unifies what used to be three
  # divergent delete paths (dashboard, API, HardDeleteAccountJob). Dokku-free:
  # host dokku is quiesced, so this file never shells out to it — stale
  # dokku-side metadata sits inert until W8 wipes /home/dokku wholesale.
  #
  # Every step is best-effort (log + collect a warning + continue) EXCEPT
  # the final app.destroy!, which must succeed or raise.
  class Destroyer
    Result = Struct.new(:destroyed_db_names, :warnings, keyword_init: true)

    # stack.remove failed under strict_teardown: nothing was touched, the app
    # row stays, the caller retries (AppDestroyJob re-enqueues itself).
    class TeardownFailed < StandardError; end

    def self.call(app, progress: nil, strict_teardown: false)
      new(app, progress: progress, strict_teardown: strict_teardown).call
    end

    # Cheap synchronous pre-check for callers that enqueue AppDestroyJob,
    # so "a deploy is running" is answered in the request.
    def self.ensure_idle!(app)
      new(app).send(:ensure_idle!)
    end

    # progress: optional Apps::DeletionProgress (or anything with #step),
    # told as each step starts/finishes so the dashboard can show it live.
    # strict_teardown: raise TeardownFailed instead of deleting the row when
    # stack.remove fails. Off by default (HardDeleteAccountJob must finish);
    # AppDestroyJob turns it on for every attempt but the last.
    def initialize(app, progress: nil, strict_teardown: false)
      @app = app
      @progress = progress
      @strict_teardown = strict_teardown
      @warnings = []
    end

    # A deploy younger than this blocks deletion; an older one is wedged and
    # must not make the app undeletable forever.
    IN_FLIGHT_WINDOW = 1.hour

    def call
      # Deleting mid-deploy orphaned the Swarm services: stack.remove hit the
      # live op (Busy), the row went away, then the converge created services
      # nothing can name any more. Refuse instead; callers say "retry".
      ensure_idle!

      # Exclusive-DB snapshot FIRST, before any row mutation: a DB is
      # exclusive when no OTHER app links it. Computed up front so the
      # decision is immune to the app-row cascade that happens below.
      exclusive_dbs = @app.database_services.select { |db| db.app_records.where.not(id: @app.id).empty? }

      bucket = @app.object_storage_bucket
      # Exact names only (never a wokku-<name>- prefix: app "foo" must not
      # take "foo-bar"'s volumes). Read before any row mutation.
      volume_names = @app.all_volume_names

      # Flagged apps run as Swarm services — tear the stack down BEFORE the
      # record cascade (lifecycle_ops is dependent: :destroy) so the services
      # and swarm_port are freed. remove_if_flagged! already swallows its own
      # Failed/Timeout/Busy/RecordNotUnique; this rescue is belt-and-suspenders
      # so an unexpected error still doesn't block the destroy.
      # ::-prefixed: app/services/apps/lifecycle/ (Apps::Lifecycle) shadows the
      # top-level Lifecycle module from inside this Apps namespace.
      # Busy propagates (row kept, caller retries); other failures are
      # best-effort like every step but the row.
      if @app.wokkud_lifecycle?
        tear_down_stack!
        # Every build image: an empty keep-list prunes all tags from the
        # host registry and untags the host's local copies (wokkud), which
        # otherwise stayed on disk forever (GBs per deleted app). Waits so
        # the op finishes before the app-row cascade deletes it.
        best_effort("remove images for #{@app.name}", step: "Removing build images") do
          ::Lifecycle::Ops.issue!(@app, "registry.prune", { "repo" => "wokku/#{@app.name}", "keep_tags" => [] },
                                  wait: true, timeout: 120)
        end
      end

      # After the stack is gone (a mounted volume can't be removed) and while
      # the app row still exists (the final backup's Backup row references it).
      if volume_names.any?
        best_effort("remove data volumes for #{@app.name}", step: "Removing data volumes") { remove_volumes(volume_names) }
      end

      best_effort("remove DNS records for #{@app.name}", step: "Removing DNS records") do
        Wokku.config.dns_provider.delete_app_record(@app.name)
      end

      best_effort("remove bare git repo #{@app.name}", step: "Removing git repository") { Git::BareRepo.new(@app.name).remove! }

      best_effort("delete logs for #{@app.name}") { Logs::Store.destroy_app!(@app) }

      # Must succeed or raise — deletion converges on the app row going away
      # even if DB teardown below fails; a stuck app row would not.
      @progress&.step("Deleting app record, config and history", :running)
      @app.destroy!
      @progress&.step("Deleting app record, config and history", :done)

      destroyed_db_names = []
      exclusive_dbs.each do |db|
        best_effort("destroy database #{db.name}", step: "Deleting #{db.service_type} database #{db.name}") do
          DatabaseProvisioner.destroy!(database_service: db)
          destroyed_db_names << db.name
        end
      end

      # After the app row is gone (FK nulled the bucket's app_record_id), so
      # Provisioner.destroy! skips env/restart. On failure it leaves the row
      # `deleting`; the job retries it (and UsageRefreshJob sweeps orphans hourly).
      if bucket
        best_effort("destroy object storage bucket #{bucket.name}", step: "Deleting object storage bucket") do
          ObjectStorage::Provisioner.destroy!(bucket.reload)
        rescue StandardError
          ObjectStorage::DeprovisionJob.perform_later(bucket.id)
          raise
        end
      end

      Result.new(destroyed_db_names: destroyed_db_names, warnings: @warnings)
    end

    private

    TEARDOWN_STEP = "Stopping and removing containers"

    # A failed stack.remove used to be best-effort: the row went, the Swarm
    # services kept running with nothing left to name them (nawala-check,
    # 2026-12). Strict: raise before any mutation so the delete retries.
    # Otherwise (last attempt): delete anyway, but say so loudly.
    def tear_down_stack!
      @progress&.step(TEARDOWN_STEP, :running)
      ::Lifecycle::Ops.remove!(@app, wait: true)
      @progress&.step(TEARDOWN_STEP, :done)
    rescue ::Lifecycle::Ops::Busy
      @progress&.step(TEARDOWN_STEP, :waiting)
      raise
    rescue => e
      if @strict_teardown
        @progress&.step(TEARDOWN_STEP, :waiting)
        raise TeardownFailed, "#{@app.name}: #{e.class}: #{e.message}"
      end
      @progress&.step(TEARDOWN_STEP, :warning)
      message = "Apps::Destroyer: failed to tear down Swarm stack for #{@app.name}: #{e.message}"
      Rails.logger.warn(message)
      @warnings << message
      if defined?(Sentry)
        Sentry.capture_message("App #{@app.name} deleted, but its services may still be running on #{@app.server&.name}",
                               level: :error, extra: { app: @app.name, error: "#{e.class}: #{e.message}" })
      end
    end

    def ensure_idle!
      in_flight = @app.deploys.where(status: [ :pending, :building ]).where(created_at: IN_FLIGHT_WINDOW.ago..).exists?
      raise ::Lifecycle::Ops::Busy, @app if in_flight
    end

    # Per volume, independently: paid owners get a final backup first, and a
    # failed backup keeps that volume on the host (never delete unbacked data).
    def remove_volumes(names)
      plan = @app.owner_plan
      paid = plan && !plan.free?
      names.each do |name|
        next unless Apps::Volumes.exists?(@app.server, name)
        VolumeBackupService.new(@app, "/var/lib/docker/volumes/#{name}/_data").perform! if paid
        Apps::Volumes.remove!(@app.server, name)
      rescue => e
        message = "Apps::Destroyer: data volume #{name} of #{@app.name} not removed: #{e.message}"
        Rails.logger.warn(message)
        @warnings << message
        Sentry.capture_exception(e, extra: { app_id: @app.id, volume: name, action: "destroy_volume" }) if defined?(Sentry)
      end
    end

    def best_effort(description, step: nil)
      @progress&.step(step, :running) if step
      yield
      @progress&.step(step, :done) if step
    rescue ::Lifecycle::Ops::Busy
      @progress&.step(step, :waiting) if step
      raise
    rescue => e
      @progress&.step(step, :warning) if step
      message = "Apps::Destroyer: failed to #{description}: #{e.message}"
      Rails.logger.warn(message)
      @warnings << message
    end
  end
end
