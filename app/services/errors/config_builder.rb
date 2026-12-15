require "digest"

module Errors
  # Per-app keys and limits for one server's errors unit; #version is the ETag.
  class ConfigBuilder
    def initialize(server)
      @server = server
    end

    def as_json(*)
      month = Time.now.utc.strftime("%Y-%m")
      {
        enabled: @server.wokkud_errors_enabled,
        apps: @server.app_records.order(:name, :id).map do |app|
          limits = Wokku.config.error_limits_for(app)
          count = app.errors_month == month ? app.errors_monthly_count : 0
          { app_id: app.id, project_id: app.errors_project_id, public_key: app.errors_public_key, per_second: limits[:per_second], burst: limits[:burst],
            over_monthly_cap: count >= limits[:monthly_events] }
        end
      }
    end

    def version
      Digest::SHA256.hexdigest(as_json.to_json)
    end
  end
end
