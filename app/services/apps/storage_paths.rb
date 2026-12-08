module Apps
  # Validation rules for app data folders (persistent named volumes).
  module StoragePaths
    class Invalid < StandardError; end

    MAX_FOLDERS = 5
    CODE_DIRS = %w[/app /usr/src/app /var/www /srv/app].freeze
    MAX_LENGTH = 255
    SYSTEM_DIRS = %w[/etc /proc /sys /dev /run].freeze

    COPY_NOTICE = "This folder already holds data from the image. Wokku will copy it into a persistent volume and restart the app."

    # Customer-facing reasons, in the request's locale (dashboard: the user's;
    # API: en unless the client asks). Keys in config/locales/*/ui_strings.yml.
    def self.msg(key, **opts) = I18n.t("resources.data_folders.errors.#{key}", **opts)

    # A customer add (API + dashboard). Returns :added, or :copying when the
    # path is one of the image's VOLUMEs: mounting an empty named volume there
    # would strand the data in the anonymous one, so the detector copies it.
    # Enqueues the converge either way; raises Invalid with the reason.
    def self.add_custom!(app, raw)
      raise Invalid, msg(:required) if raw.to_s.strip.empty?
      path = AppRecord.normalize_storage_path(raw)
      cfg = image_config_for(app)
      reason = error_for(app, path, workdir: cfg&.dig(:workdir), custom: true)
      raise Invalid, reason if reason

      known = Array(app.storage_mounts) + Array(app.storage_mounts_ignored)
      if cfg && !known.include?(path) && cfg[:volumes].map { |v| AppRecord.normalize_storage_path(v) }.include?(path)
        raise Invalid, msg(:not_running) unless app.running?
        app.update!(volumes_checked_image: nil)
        ApplyStorageJob.perform_later(app.id, detect: true)
        return :copying
      end

      # Re-attaching this app's own detached volume is fine; any other volume
      # by that name is a leftover we must never mount.
      host_free!(app, path) unless known.include?(path)
      app.add_storage_folder!(path, source: "custom")
      ApplyStorageJob.perform_later(app.id)
      :added
    end

    def self.remove_custom!(app, raw)
      app.remove_storage_folder!(raw)
      ApplyStorageJob.perform_later(app.id)
    end

    # Best-effort, never pulls (30 s proxy): nil when there's no deploy yet
    # or the host can't answer — the add still validates without it.
    def self.image_config_for(app)
      ref = ::Lifecycle::Ops.current_image_ref(app)
      ref.presence && Apps::Volumes.image_config(app.server, ref, pull: false)
    rescue StandardError
      nil
    end

    def self.host_free!(app, path)
      taken = begin
        Apps::Volumes.exists?(app.server, app.volume_name_for(path), timeout: 8)
      rescue StandardError
        raise Invalid, msg(:host_unverified)
      end
      raise Invalid, msg(:host_taken) if taken
    end

    # Returns a reason string, or nil when the path is acceptable.
    # custom: true means a customer-typed folder (extra guards on app code dirs).
    def self.error_for(app, path, workdir: nil, custom: true)
      path = path.to_s
      return msg(:not_absolute) unless path.start_with?("/")
      return msg(:too_long) if path.length > MAX_LENGTH
      return msg(:invalid_chars) if path.match?(/[[:cntrl:]]/) || path.split("/").include?("..")
      path = AppRecord.normalize_storage_path(path)
      return msg(:root) if path == "/"
      return msg(:not_canonical) if path.split("/").drop(1).any? { |s| s.empty? || s == "." }
      return msg(:system) if SYSTEM_DIRS.any? { |d| path == d || path.start_with?("#{d}/") }

      if custom
        if workdir.present?
          wd = AppRecord.normalize_storage_path(workdir)
          return msg(:hides_code) if path == wd || wd.start_with?("#{path}/")
        end
        return msg(:hides_code) if CODE_DIRS.any? { |d| path == d || d.start_with?("#{path}/") }
      end

      mounts = Array(app.storage_mounts)
      return msg(:too_many, max: MAX_FOLDERS) if !mounts.include?(path) && mounts.size >= MAX_FOLDERS

      # Same check as AppRecord#storage_volumes_unclaimed, as a friendly reason up front.
      clash = AppRecord.volume_names_claimed_on(app.server_id, except_id: app.id).include?(app.volume_name_for(path))
      msg(:clash) if clash
    end
  end
end
