# The single source of truth for a host's routing state (Track B phase B1).
# Canonical: fixed key insertion order + sorted apps/domains, so
# JSON.generate is deterministic and #version is a stable content hash.
# Computed on demand, no stored version — nothing to invalidate.
# ponytail: builds the full config on every heartbeat (~21 apps on jkt-01);
# cache per-server if hosts x apps ever makes this measurable.
module Routers
  class ConfigBuilder
    def initialize(server)
      @server = server
    end

    def as_json
      cert = WildcardCertificate.current
      {
        "listen_mode" => @server.wokkud_router_enabled? ? "live" : "shadow",
        "wildcard_cert" => cert && {
          "fullchain_pem" => cert.fullchain_pem,
          "key_pem" => cert.key_pem,
          "sans" => cert.sans
        },
        "apps" => apps_json
      }
    end

    def version
      Digest::SHA256.hexdigest(JSON.generate(as_json))
    end

    private

    def apps_json
      control_plane_entries + static_entries + errors_entries + app_entries
    end

    # Fixed hostname → local port on one host, for platform services that
    # aren't customer apps (e.g. RustFS object storage at s3.wokku.cloud).
    # WOKKU_STATIC_ROUTES="<server-name> <hostname> <dial>, ..." — unset
    # means no entries, so the config bytes and version hash are unchanged.
    # ponytail: env-driven, needs a deploy to change; a DB table if these
    # ever become customer-managed. Hostname must sit under the wildcard cert.
    def static_entries
      ENV["WOKKU_STATIC_ROUTES"].to_s.split(",").filter_map do |spec|
        server_name, hostname, dial = spec.split
        next unless server_name == @server.name && hostname && dial

        {
          "name" => "static-#{hostname}",
          "container_port" => 0,
          "domains" => [ { "hostname" => hostname, "tls" => "wildcard" } ],
          "upstreams" => [ { "dial" => dial } ]
        }
      end
    end

    # wokkud errors ingest: the errors host proxies to the local `wokkud errors`
    # unit. Absent (config bytes and version hash unchanged) unless the
    # server's flag is on and a host resolves.
    def errors_entries
      host = @server.errors_host_resolved
      return [] unless @server.wokkud_errors_enabled? && host.present?

      [ {
        "name" => "wokku-errors",
        "container_port" => 0,
        "domains" => [ { "hostname" => host, "tls" => Domain.new(hostname: host).managed_subdomain? ? "wildcard" : "on_demand" } ],
        "upstreams" => [ { "dial" => ENV.fetch("WOKKUD_ERRORS_ADDR", "127.0.0.1:9781") } ]
      } ]
    end

    # Self-host: the dashboard itself rides the same Caddy on 80/443 —
    # a synthetic app entry at the canonical apex dialing the local puma
    # (WOKKU_CONTROL_PLANE_UPSTREAM, e.g. 127.0.0.1:3000). The managed
    # cloud never sets the env (its control plane sits behind kamal-proxy
    # on a separate box), so its config bytes — and version hashes — are
    # untouched.
    def control_plane_entries
      upstream = ENV["WOKKU_CONTROL_PLANE_UPSTREAM"]
      return [] if upstream.blank?

      [ {
        "name" => "wokku-control-plane",
        "container_port" => 3000,
        "domains" => [ { "hostname" => Wokku.config.canonical_domain, "tls" => "on_demand" } ],
        "upstreams" => [ { "dial" => upstream } ]
      } ]
    end

    def app_entries
      @server.app_records.includes(:domains, dyno_allocations: :dyno_tier).order(:name).filter_map do |app|
        domains = app.domains.sort_by(&:hostname)
        next if domains.empty?
        entry = {
          "name" => app.name,
          "container_port" => app.container_port,
          "domains" => domains.map { |d| { "hostname" => d.hostname, "tls" => tls_mode(d) } },
          "upstreams" => upstreams_for(app)
        }
        # W7: real maintenance flag — wokkud renders the app's vhosts as a
        # Caddy static 503 instead of reverse_proxy. Emitted only when true
        # (appended last) so every other app's JSON — and therefore the
        # config version hash — is byte-identical to before the flag existed.
        entry["maintenance"] = true if app.maintenance_mode?
        # Wake-on-request: a sleeping free-tier app's vhosts proxy to the
        # control plane's wake endpoint. Appended last and only while
        # sleeping, so awake apps' JSON (and the version hash) stays
        # byte-identical. Billing-suspended paid apps also sit at
        # status: sleeping — sleeping_tier? keeps them off the wake path.
        if app.sleeping? && app.sleeping_tier?
          entry["wake"] = { "upstream" => Wokku.config.control_plane_host, "path" => "/__wake/#{app.wake_token}" }
        end
        entry
      end
    end

    # Apps dial their stable swarm-published port directly. An app with no
    # swarm_port yet gets no upstreams, so the router leaves it unrouted until
    # converge allocates the port.
    def upstreams_for(app)
      if app.wokkud_lifecycle? && app.swarm_port.present?
        [ { "dial" => "127.0.0.1:#{app.swarm_port}" } ]
      else
        []
      end
    end

    # wildcard  — covered by the platform cert pushed in the payload
    # on_demand — custom domain, DNS-verified: Caddy issues via HTTP-01 on
    #             first hit, gated by the tls_allowed ask endpoint
    # none      — custom domain not yet verified: no issuance possible
    def tls_mode(domain)
      return "wildcard" if domain.managed_subdomain?
      domain.dns_verified? ? "on_demand" : "none"
    end
  end
end
