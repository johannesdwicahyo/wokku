class LogDrain < ApplicationRecord
  KINDS = %w[https syslog].freeze
  MAX_PER_APP = 3
  SYSLOG_URL = %r{\Asyslog\+tls://[^/\s:]+:\d+\z}

  belongs_to :app_record

  encrypts :token

  # kind follows the URL scheme unless given explicitly.
  before_validation { self.kind = url.to_s.start_with?("syslog+tls://") ? "syslog" : "https" if kind.blank? }

  validates :kind, inclusion: { in: KINDS }
  validates :url, presence: true
  validate :url_matches_kind
  validate :no_userinfo
  validate :public_destination
  validate :under_per_app_limit

  # What team members (viewers included) see: scheme://host[:port], plus "/…"
  # when anything follows. Paths carry tokens too (Sumo /receiver/v1/http/<t>,
  # Loggly /inputs/<t>/…), so no path, query, fragment or userinfo is shown.
  # Logs::ConfigBuilder still sends the full URL to the host.
  def display_url
    u = URI.parse(url.to_s)
    port = ":#{u.port}" if u.port && u.port != u.default_port
    rest = "/…" if u.path.to_s.delete_prefix("/").present? || u.query || u.fragment
    "#{u.scheme}://#{u.host}#{port}#{rest}"
  rescue URI::InvalidURIError
    ""
  end

  private

  def no_userinfo
    errors.add(:url, :userinfo) if URI.parse(url.to_s).userinfo.present?
  rescue URI::InvalidURIError
    nil # url_matches_kind reports it
  end

  def url_matches_kind
    case kind
    when "https" then errors.add(:url, "must be an https URL") unless URI.parse(url.to_s).is_a?(URI::HTTPS)
    when "syslog" then errors.add(:url, "must look like syslog+tls://host:port") unless url.to_s.match?(SYSLOG_URL)
    end
  rescue URI::InvalidURIError
    errors.add(:url, "is not a valid URL")
  end

  def public_destination
    return if url.blank? || errors.include?(:url)

    # syslog+tls:// has a host:port form URI parses fine; swap the scheme for the check.
    target = kind == "syslog" ? url.sub("syslog+tls://", "tls://") : url
    errors.add(:url, "must point to a public address") unless Logs::Destination.public?(target)
  end

  def under_per_app_limit
    return unless app_record_id

    others = self.class.where(app_record_id: app_record_id).where.not(id: id).count
    errors.add(:base, "at most #{MAX_PER_APP} log drains per app") if others >= MAX_PER_APP
  end
end
