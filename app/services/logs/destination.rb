require "resolv"
require "ipaddr"
require "uri"

module Logs
  # Is a log-drain URL safe to connect to? Mirrors wokkud/internal/logs/guard.go
  # (BlockedIP), plus the control plane's and every known server's addresses.
  # Fails closed: unparseable or unresolvable means not public.
  module Destination
    BLOCKED = %w[
      127.0.0.0/8 10.0.0.0/8 172.16.0.0/12 192.168.0.0/16 169.254.0.0/16
      0.0.0.0/8 100.64.0.0/10 198.18.0.0/15 224.0.0.0/4 240.0.0.0/4
      ::1/128 ::/128 ::/96 64:ff9b::/96 2001::/32 2002::/16
      fc00::/7 fe80::/10 fec0::/10 ff00::/8
    ].map { |c| IPAddr.new(c) }.freeze

    def self.public?(url)
      host = URI.parse(url.to_s).host
      return false if host.blank?

      host = host.delete_prefix("[").delete_suffix("]")
      addrs = resolve(host)
      return false if addrs.empty?

      extra = internal_addrs
      addrs.none? { |a| blocked?(a, extra) }
    rescue URI::InvalidURIError, IPAddr::Error, Resolv::ResolvError
      false
    end

    def self.blocked?(addr, extra)
      ip = IPAddr.new(addr)
      ip = ip.native if ip.ipv4_mapped?
      BLOCKED.any? { |b| b.family == ip.family && b.include?(ip) } || extra.include?(ip)
    end

    def self.resolve(host)
      return [ host ] if host.match?(Resolv::IPv4::Regex) || host.include?(":")

      Resolv.getaddresses(host)
    end

    def self.internal_addrs
      hosts = [ Wokku.config.control_plane_host, *Server.pluck(:host) ].compact_blank
      hosts.flat_map { |h| resolve(h) }.filter_map do |a|
        ip = IPAddr.new(a)
        ip.ipv4_mapped? ? ip.native : ip
      rescue IPAddr::Error
        nil
      end
    end
    private_class_method :blocked?, :resolve, :internal_addrs
  end
end
