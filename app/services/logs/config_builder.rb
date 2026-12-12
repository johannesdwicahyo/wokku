require "digest"

module Logs
  # Per-app retention, rate limits and enabled drains for one server's logs unit.
  class ConfigBuilder
    RATE_LIMIT = 200
    BURST = 2000

    def initialize(server)
      @server = server
    end

    def as_json(*)
      apps = @server.app_records.to_a
      drains = LogDrain.where(app_record_id: apps.map(&:id), enabled: true).order(:created_at).group_by(&:app_record_id)
      {
        "apps" => apps.to_h do |app|
          [ app.name, {
            "retention_days" => Wokku.config.log_retention_days_for(app),
            "rate_limit" => RATE_LIMIT,
            "burst" => BURST,
            "drains" => Array(drains[app.id]).map { |d| { "id" => d.id, "kind" => d.kind, "url" => d.url, "token" => d.token } }
          } ]
        end
      }
    end

    def etag
      Digest::SHA256.hexdigest(as_json.to_json)
    end
  end
end
