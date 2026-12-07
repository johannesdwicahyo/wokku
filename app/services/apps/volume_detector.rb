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
    end

    def call
      return [] if @image_ref == @app.volumes_checked_image
      server = @app.server
      cfg = Apps::Volumes.image_config(server, @image_ref)
      known = Array(@app.storage_mounts) + Array(@app.storage_mounts_ignored)
      candidates = cfg[:volumes].map { |p| AppRecord.normalize_storage_path(p) }.uniq - known
      ok, bad = candidates.partition do |p|
        Apps::StoragePaths.error_for(@app, p, workdir: cfg[:workdir], custom: false).nil?
      end
      room = [ Apps::StoragePaths::MAX_FOLDERS - Array(@app.storage_mounts).size, 0 ].max
      added = ok.first(room)
      skipped = bad + ok.drop(room)
      Rails.logger.info("[VolumeDetector] #{@app.name}: skipped #{skipped.join(', ')}") if skipped.any?

      added.each { |path| copy_into_named(server, path) }
      added.each { |path| @app.add_storage_folder!(path, source: "detected") }
      if added.any?
        team = @app.team
        Activity.log(user: team&.owner, team: team, action: "app.storage.detected", target: @app, metadata: { paths: added })
      end
      @app.update!(volumes_checked_image: @image_ref)
      added
    rescue => e
      Rails.logger.warn("[VolumeDetector] #{@app.name}: #{e.class}: #{e.message}")
      Sentry.capture_exception(e, extra: { app: @app.name, image_ref: @image_ref }) if defined?(Sentry)
      []
    end

    private

    def copy_into_named(server, path)
      source = Apps::Volumes.anonymous_source(server, @app.name, path)
      to = @app.volume_name_for(path)
      return if source.nil? || Apps::Volumes.exists?(server, to)
      begin
        Apps::Volumes.copy!(server, from: source, to: to)
      rescue
        # Remove the partial copy so the next converge doesn't mount it as complete.
        Apps::Volumes.remove!(server, to)
        raise
      end
    end
  end
end
