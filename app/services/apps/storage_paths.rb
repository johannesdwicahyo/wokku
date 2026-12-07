module Apps
  # Validation rules for app data folders (persistent named volumes).
  module StoragePaths
    class Invalid < StandardError; end

    MAX_FOLDERS = 5
    CODE_DIRS = %w[/app /usr/src/app /var/www /srv/app].freeze
    MAX_LENGTH = 255
    SYSTEM_DIRS = %w[/etc /proc /sys /dev /run].freeze

    # Returns a reason string, or nil when the path is acceptable.
    # custom: true means a customer-typed folder (extra guards on app code dirs).
    def self.error_for(app, path, workdir: nil, custom: true)
      path = path.to_s
      return "must be an absolute path" unless path.start_with?("/")
      return "is too long" if path.length > MAX_LENGTH
      return "contains invalid characters" if path.match?(/[[:cntrl:]]/) || path.split("/").include?("..")
      path = AppRecord.normalize_storage_path(path)
      return "cannot be the root folder" if path == "/"
      return "must be a canonical path" if path.split("/").drop(1).any? { |s| s.empty? || s == "." }
      return "is a system folder" if SYSTEM_DIRS.any? { |d| path == d || path.start_with?("#{d}/") }

      if custom
        if workdir.present?
          wd = AppRecord.normalize_storage_path(workdir)
          return "would hide the app's code" if path == wd || wd.start_with?("#{path}/")
        end
        return "would hide the app's code" if CODE_DIRS.any? { |d| path == d || d.start_with?("#{path}/") }
      end

      mounts = Array(app.storage_mounts)
      return "too many data folders (max #{MAX_FOLDERS})" if !mounts.include?(path) && mounts.size >= MAX_FOLDERS

      vol = app.volume_name_for(path)
      clash = AppRecord.where(server_id: app.server_id).where.not(id: app.id).any? { |o| o.all_volume_names.include?(vol) }
      "conflicts with another app's volume" if clash
    end
  end
end
