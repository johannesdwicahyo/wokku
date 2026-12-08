# Daily, alert-only: wokku-* volumes on a host that no app on that server (nor
# wokkud itself) owns — leftovers of deleted apps that a reused name would
# otherwise inherit. NEVER removes anything; a human decides.
class LeftoverVolumeAuditJob < ApplicationJob
  queue_as :default

  # wokkud-owned volumes (wokkud/internal/builder/rootless.go, scanner/scanner.go).
  INFRA = %w[wokku-buildkit-cache wokku-trivy-cache].freeze

  def perform
    leftovers = Server.find_each.each_with_object({}) do |server, found|
      names = Apps::Volumes.wokku_volumes(server) - INFRA - AppRecord.volume_names_claimed_on(server.id)
      found[server.name] = names.sort if names.any?
    rescue StandardError => e
      Rails.logger.warn("LeftoverVolumeAuditJob: couldn't list volumes on #{server.name}: #{e.message}")
    end
    return if leftovers.empty?

    leftovers.each { |server, names| Rails.logger.warn("LeftoverVolumeAuditJob: #{server}: #{names.join(', ')}") }
    Sentry.capture_message("Leftover volumes on #{leftovers.keys.join(', ')}", level: :warning, extra: leftovers) if defined?(Sentry)
  end
end
