module Apps
  # Turns an image's declared VOLUMEs into data folders, copying any running
  # container's anonymous volume into the named one first. Never raises.
  class VolumeDetector
    def self.call(app, image_ref)
      new(app, image_ref).call
    end

    def initialize(app, image_ref)
      @app = app
      @image_ref = image_ref
      @plan = []
    end

    def call
      return [] if @image_ref == @app.volumes_checked_image
      created = []
      server = @app.server
      cfg = Apps::Volumes.image_config(server, @image_ref)
      known = Array(@app.storage_mounts) + Array(@app.storage_mounts_ignored)
      candidates = cfg[:volumes].map { |p| AppRecord.normalize_storage_path(p) }.uniq - known
      ok, bad = candidates.partition do |p|
        Apps::StoragePaths.error_for(@app, p, workdir: cfg[:workdir], custom: false).nil?
      end
      room = [ Apps::StoragePaths::MAX_FOLDERS - Array(@app.storage_mounts).size, 0 ].max
      wanted = ok.first(room)
      skipped = bad + ok.drop(room)

      # Resolve every source while the app is still running.
      plan = @plan = wanted.filter_map do |path|
        to = @app.volume_name_for(path)
        source = Apps::Volumes.anonymous_source(server, @app.name, path)
        if Apps::Volumes.exists?(server, to)
          # An unverified leftover (e.g. a deleted app's that couldn't be
          # removed): never mount it, never overwrite it — a human decides.
          msg = "unverified leftover volume #{to} for #{@app.name} #{path}"
          Rails.logger.warn("[VolumeDetector] #{msg}")
          Sentry.capture_message(msg) if defined?(Sentry)
          next
        end
        { path: path, to: to, source: source, copy: source.present? }
      end
      added = plan.map { |h| h[:path] }
      Rails.logger.info("[VolumeDetector] #{@app.name}: skipped #{skipped.join(', ')}") if skipped.any?

      if plan.any? { |h| h[:copy] }
        # Consistent snapshot: stop the app first; the volumes outlive the tasks.
        # The outer converge restarts it with the new mounts.
        ::Lifecycle::Ops.converge!(@app, formation: ::Lifecycle::Ops.stop_formation(@app), allow_empty: true, detect_volumes: false)
        plan.select { |h| h[:copy] }.each do |h|
          created << h[:to]
          Apps::Volumes.copy!(server, from: h[:source], to: h[:to])
        end
      end

      AppRecord.transaction do
        added.each { |path| @app.add_storage_folder!(path, source: "detected") }
        if added.any?
          team = @app.team
          Activity.log(user: team&.owner, team: team, action: "app.storage.detected", target: @app, metadata: { paths: added })
        end
        @app.update!(volumes_checked_image: @image_ref)
      end
      added
    rescue => e
      cleanup(created)
      # A rolled-back transaction keeps the new in-memory values; the caller's
      # converge reads this same object, so restore it from the DB.
      begin
        @app.reload
      rescue => re
        Sentry.capture_exception(re, extra: { app: @app.name }) if defined?(Sentry)
      end
      Rails.logger.warn("[VolumeDetector] #{@app.name}: #{e.class}: #{e.message}")
      # Registry throttling (lscr.io): nothing was planned yet; the next deploy checks again.
      return [] if e.message.include?("toomanyrequests") && @plan.empty?
      # The recovery handle: the anonymous volumes still hold the data.
      sources = @plan.select { |h| h[:copy] }.to_h { |h| [ h[:path], h[:source] ] }
      Sentry.capture_exception(e, extra: { app: @app.name, image_ref: @image_ref, sources: sources }) if defined?(Sentry)
      log_failure(sources, e) if sources.any?
      []
    end

    private

    def log_failure(sources, error)
      team = @app.team
      Activity.log(user: team&.owner, team: team, action: "app.storage.detect_failed", target: @app,
                   metadata: { sources: sources, error: "#{error.class}: #{error.message}" })
    rescue => e
      Rails.logger.warn("[VolumeDetector] #{@app.name}: detect_failed not logged: #{e.message}")
    end

    # Destinations this call created: remove all, best-effort, so a later
    # converge never mounts a partial copy.
    def cleanup(created)
      created.each do |name|
        Apps::Volumes.remove!(@app.server, name)
      rescue => e
        Sentry.capture_exception(e, extra: { app: @app.name, volume: name }) if defined?(Sentry)
      end
    end
  end
end
