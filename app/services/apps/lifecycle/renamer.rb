module Apps
  module Lifecycle
    # wokkud-native rename (W7 Phase 3, replaced the dokku rename wire). Ordering is
    # the safety contract — a mid-failure must leave the app SERVING:
    #
    #   1. Rename control-plane rows (app + canonical Domain) in one txn.
    #      The old Swarm services are untouched and keep serving.
    #   2. Converge the new-name services on a FRESH swarm port (the old web
    #      service still publishes the old one — Swarm ingress ports are
    #      cluster-unique). Any failure rolls the rows back and raises loud:
    #      the old stack never stopped, the app never went down.
    #   3. Only after the new stack is verified up (converge! waits for the
    #      op to succeed): remove the old-name services and clean up legacy
    #      Domain rows, bare repo, DNS — all best-effort, never blocking.
    #
    # Data folders (named volumes) break step 1's "untouched": they're copied
    # under a stopped old stack first (#move_volumes!), so an app WITH folders
    # has brief downtime; any failure restarts the old name on its intact
    # volumes. Old volumes are removed only after step 3.
    #
    # Registry note: old deploys' image refs keep the wokku/<old-name> repo
    # name; rollback rows are left alone on purpose — those tags still exist
    # and remain rollback-able, they just live under the old repo name.
    class Renamer
      NAME_REGEX = /\A[a-z0-9][a-z0-9-]{1,49}\z/

      def initialize(app)
        @app = app
      end

      # Data folders are copied under a stopped stack — minutes, past the
      # ~30 s proxy cap — so callers run those renames in RenameAppJob.
      def background?
        @app.wokkud_lifecycle? && @app.all_volume_names.any?
      end

      # The cheap checks, also run up front by a caller that queues the job.
      def validate!(new_name)
        new_name = new_name.to_s.strip
        unless new_name.match?(NAME_REGEX)
          raise Apps::Lifecycle::Error.new("Invalid app name (lowercase letters, digits, hyphens; 2-50 chars)", code: :invalid_name)
        end

        if AppRecord.where(server_id: @app.server_id, name: new_name).where.not(id: @app.id).exists?
          raise Apps::Lifecycle::Error.new("Name already taken on this server", code: :name_taken)
        end
        new_name
      end

      def call!(new_name)
        new_name = new_name.to_s.strip
        return @app if new_name == @app.name

        validate!(new_name)

        old_name = @app.name
        old_port = @app.swarm_port
        # Resolved BEFORE the row rename: Deploy#wokkud_image_ref derives the
        # registry repo from the app's CURRENT name, and the pushed tags live
        # under wokku/<old-name> — resolving after the rename would point the
        # converge at a repo that doesn't exist. blank = never deployed =
        # nothing running = no swarm dance needed.
        image_ref = current_image_ref if @app.wokkud_lifecycle?
        swarm = @app.wokkud_lifecycle? && image_ref.present?
        # A stopped/sleeping app keeps its process_scales, so a plain
        # converge would boot it under the new name. Captured before the
        # data-folder stop below, which is also what a rollback restores.
        idle = (@app.stopped? || @app.sleeping?) ? { formation: ::Lifecycle::Ops.stop_formation(@app), allow_empty: true } : {}
        # Data folders: the old stack stops (consistent copy), each volume is
        # copied to its new name, and the old volumes go only once the new
        # stack is up. Without folders the old stack never stops.
        stopped = swarm && @app.all_volume_names.any?
        moved = stopped ? move_volumes!(new_name, image_ref, idle) : []

        begin
          rename_rows!(old_name, new_name)
        rescue ActiveRecord::RecordInvalid => e
          # AppRecord's cross-app volume guard (move_volumes! checks it too, before any stop).
          @app.reload
          if stopped
            drop_volumes(moved.map(&:last))
            restore_old!(image_ref, idle)
          end
          raise Apps::Lifecycle::Error.new("Rename refused: #{e.record.errors.full_messages.to_sentence}", code: :invalid)
        end

        if swarm
          begin
            # Fresh port for the new-name web service; the old one still
            # holds old_port until it's removed below.
            @app.update!(swarm_port: nil)
            ::Lifecycle::Ops.converge!(@app, image_ref: image_ref, detect_volumes: false, **idle)
          rescue StandardError => e
            # Abort loud: roll the rows back — the app is back under the old
            # name (on its intact old volumes, restarted if the copy stopped it).
            # swarm_port unconditionally back to old_port: converge! may have
            # allocated a fresh one, and Caddy must keep dialing the port the
            # old web service publishes.
            @app.update!(swarm_port: old_port)
            rename_rows!(new_name, old_name)
            if stopped
              drop_volumes(moved.map(&:last))
              restore_old!(image_ref, idle)
            end
            raise Apps::Lifecycle::Error.new("Rename aborted, app unchanged — new stack failed to start: #{e.message}", code: :dokku_error)
          end
          remove_old_swarm_stack(old_name, new_name)
          drop_volumes(moved.map(&:first))
        end

        cleanup_legacy_domains(old_name)
        move_bare_repo(old_name, new_name)
        reshuffle_dns(old_name, new_name)
        @app
      end

      private

      # Same fallback chain Lifecycle::Ops.converge! uses: last succeeded
      # wokkud-built Deploy, else the last succeeded stack.converge op's
      # persisted image_ref (adopted apps). Op params store the literal ref
      # string, so both paths yield a wokku/<old-name> ref that really exists.
      def current_image_ref = ::Lifecycle::Ops.current_image_ref(@app)

      # Returns [[old, new], ...] for the volumes copied. Any failure (or a
      # new name already on the host or claimed by another app — never merge
      # into someone else's or a leftover) drops only the copies this rename created, restarts
      # the old name as it was, and aborts with the rows untouched.
      def move_volumes!(new_name, image_ref, idle)
        created = []
        stopped = false
        server = @app.server
        prefix = "wokku-#{@app.name}-"
        # Mounts AND ignored folders: an ignored volume left under the old
        # name would be mounted by the next app to take that name.
        pairs = @app.all_volume_names.map { |old| [ old, "wokku-#{new_name}-#{old.delete_prefix(prefix)}" ] }
        # Same guard as Apps::StoragePaths: x's /bar/data renamed to foo is
        # wokku-foo-bar-data, which is app foo-bar's /data.
        clash = pairs.map(&:last) & AppRecord.volume_names_claimed_on(@app.server_id, except_id: @app.id)
        raise "volume #{clash.join(', ')} belongs to another app on this server" if clash.any?
        taken = pairs.map(&:last).select { |n| Apps::Volumes.exists?(server, n) }
        raise "volume #{taken.join(', ')} already exists on the host" if taken.any?
        pairs.select! { |old, _| Apps::Volumes.exists?(server, old) }

        stopped = true # set before the call: a failed stop may still have half-applied
        ::Lifecycle::Ops.converge!(@app, formation: ::Lifecycle::Ops.stop_formation(@app), allow_empty: true, detect_volumes: false)
        pairs.each do |from, to|
          created << to # before copy!: it creates the destination first
          Apps::Volumes.copy!(server, from: from, to: to)
        end
        pairs
      rescue StandardError => e
        drop_volumes(created)
        restore_old!(image_ref, idle) if stopped
        raise Apps::Lifecycle::Error.new("Rename aborted, app unchanged — data folders not copied: #{e.message}", code: :volume_copy_failed)
      end

      def restore_old!(image_ref, idle)
        ::Lifecycle::Ops.converge!(@app, image_ref: image_ref, detect_volumes: false, **idle)
      rescue StandardError => e
        report(e, "Renamer: #{@app.name} not restarted after aborted rename", action: "rename_restore")
      end

      def drop_volumes(names)
        names.each do |name|
          Apps::Volumes.remove!(@app.server, name)
        rescue StandardError => e
          report(e, "Renamer: volume #{name} not removed (prune manually)", action: "rename_volume_remove")
        end
      end

      def report(error, message, action:)
        Rails.logger.warn("#{message}: #{error.message}")
        Sentry.capture_exception(error, extra: { app_id: @app.id, action: action }) if defined?(Sentry)
      end

      # App row + canonical Domain row flip together: Routers::ConfigBuilder
      # reads both, so Caddy always sees a consistent name/hostname pair.
      # EnvVar rows (and every other FK child) ride the app untouched.
      def rename_rows!(from, to)
        zone = Wokku.config.canonical_domain
        ActiveRecord::Base.transaction do
          @app.update!(name: to)
          if (domain = @app.domains.find_by(hostname: "#{from}.#{zone}"))
            domain.update!(hostname: "#{to}.#{zone}")
          end
        end
      end

      # stack.remove resolves the app name at CLAIM time from the app row
      # (agent lifecycle_ops claim endpoint), so old-name services can only
      # be targeted while the row briefly bears the old name again.
      # ponytail: name-flip window means a router heartbeat landing in these
      # few seconds re-renders the old name for one beat; upgrade path is an
      # explicit app-name param on stack.remove once the agent floor allows.
      # Failure never aborts — the new stack is serving; orphaned old
      # services are operator-prunable (they hold old swarm_port + RAM).
      def remove_old_swarm_stack(old_name, new_name)
        @app.update_column(:name, old_name)
        ::Lifecycle::Ops.remove!(@app, wait: true)
      rescue StandardError => e
        # A still-PENDING remove op must not outlive the name flip: claimed
        # after the ensure below it would resolve to the NEW name and tear
        # down the stack we just brought up. Seal it (terminal ops 410 the
        # agent's claim). A CLAIMED op already carries the old name — safe.
        @app.lifecycle_ops.where(kind: "stack.remove", status: :pending).find_each do |op|
          op.update!(status: :failed, error: "sealed by Renamer: rename completed before claim", finished_at: Time.current)
        end
        Rails.logger.warn("Renamer: old swarm stack #{old_name} not removed (prune manually): #{e.message}")
      ensure
        @app.update_column(:name, new_name)
      end

      # Non-canonical managed rows (legacy wokku.cloud) aren't renamed: their
      # DNS record is deleted below and never recreated, so a renamed row
      # would advertise a dead vhost. Custom-domain rows are untouched.
      def cleanup_legacy_domains(old_name)
        (Wokku.config.owned_domains - [ Wokku.config.canonical_domain ]).each do |zone|
          @app.domains.find_by(hostname: "#{old_name}.#{zone}")&.destroy
        end
      rescue StandardError => e
        Rails.logger.warn("Renamer: legacy domain cleanup for #{old_name} failed: #{e.message}")
      end

      # History rides to the new name (the B2 rename-orphaned-bare-repo fix)
      # AND the freed old path is gone, so whoever claims the old name next
      # can't clone the previous tenant's history. Never blocks the rename.
      def move_bare_repo(old_name, new_name)
        old_repo = Git::BareRepo.new(old_name)
        return unless old_repo.exists?

        new_repo = Git::BareRepo.new(new_name)
        if new_repo.exists?
          old_repo.remove!
        else
          FileUtils.mkdir_p(File.dirname(new_repo.path))
          FileUtils.mv(old_repo.path, new_repo.path)
        end
      rescue StandardError => e
        Rails.logger.warn("Renamer: failed to move bare git repo #{old_name} → #{new_name}: #{e.message}")
      end

      def reshuffle_dns(old_name, new_name)
        # New name → canonical zone only. Old name → every zone, since the
        # app may have a legacy wokku.cloud record from before any cutover.
        Wokku.config.dns_provider.create_app_record(new_name, @app.server.host)
        Wokku.config.dns_provider.delete_app_record(old_name)
      rescue StandardError => e
        Sentry.capture_exception(e, extra: { app_id: @app.id, action: "rename_dns" }) if defined?(Sentry)
      end
    end
  end
end
