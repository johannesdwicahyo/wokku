# Daily, alert-only: wokku-* volumes on a host that no app on that server (nor
# wokkud itself) owns — leftovers of deleted apps that a reused name would
# otherwise inherit — and wokku-managed Swarm services whose app is gone (a
# delete whose stack.remove failed). NEVER removes anything; a human decides.
class LeftoverVolumeAuditJob < ApplicationJob
  queue_as :default

  SERVICES = %q(docker service ls -q --filter label=wokku.managed=true | xargs -r docker service inspect --format '{{.Spec.Name}} {{index .Spec.Labels "wokku.app"}}')

  def perform
    volumes = {}
    services = {}
    Server.find_each do |server|
      names = Apps::Volumes.wokku_volumes(server) - Apps::Volumes::INFRA - AppRecord.volume_names_claimed_on(server.id)
      volumes[server.name] = names.sort if names.any?
      orphans = orphaned_services(server)
      services[server.name] = orphans if orphans.any?
    rescue StandardError => e
      Rails.logger.warn("LeftoverVolumeAuditJob: couldn't list volumes on #{server.name}: #{e.message}")
    end

    report("Leftover volumes", volumes)
    report("Orphaned services", services)
  end

  private

  # "<service> <wokku.app label>" per line; orphaned = no app of that name on this server.
  def orphaned_services(server)
    apps = server.app_records.pluck(:name).to_set
    Hosts::Ssh.new(server).run_raw(SERVICES, timeout: 30).lines.filter_map do |line|
      service, app = line.split
      service if service && !apps.include?(app)
    end.sort
  end

  def report(title, found)
    return if found.empty?

    found.each { |server, names| Rails.logger.warn("LeftoverVolumeAuditJob: #{title.downcase} on #{server}: #{names.join(', ')}") }
    Sentry.capture_message("#{title} on #{found.keys.join(', ')}", level: :warning, extra: found) if defined?(Sentry)
  end
end
