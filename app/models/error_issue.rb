# One grouped error (by fingerprint) for an app, fed by wokkud errors.
# Payloads are team-private: never surface them in the Wibawa /admin panel.
class ErrorIssue < ApplicationRecord
  belongs_to :app_record
  belongs_to :first_release, class_name: "Release", optional: true
  has_many :error_events, dependent: :delete_all
  has_many :error_issue_days, dependent: :delete_all

  enum :status, { open: "open", resolved: "resolved", ignored: "ignored" }

  validates :fingerprint, presence: true, uniqueness: { scope: :app_record_id }

  # Issues first seen in `release` or any later release of the same app, plus
  # issues with no recorded release. Callers scope to one app.
  scope :since_release, ->(release) {
    left_joins(:first_release).where("error_issues.first_release_id IS NULL OR releases.version >= ?", release.version)
  }

  # resolved_at drives regressions (Errors::Ingest reopens on a later event), so
  # resolving an already-resolved issue keeps the original time.
  def resolve!
    update!(status: "resolved", resolved_at: (resolved? && resolved_at) || Time.current)
  end

  def ignore! = update!(status: "ignored")
  def reopen! = update!(status: "open", resolved_at: nil)

  def change_status!(status)
    { "open" => :reopen!, "resolved" => :resolve!, "ignored" => :ignore! }.fetch(status.to_s).then { public_send(_1) }
  end

  def payload_sample
    error_events.where.not(payload: nil).order(occurred_at: :desc).first&.payload_hash
  end
end
