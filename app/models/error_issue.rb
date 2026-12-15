# One grouped error (by fingerprint) for an app, fed by wokkud errors.
# Payloads are team-private: never surface them in the Wibawa /admin panel.
class ErrorIssue < ApplicationRecord
  belongs_to :app_record
  belongs_to :first_release, class_name: "Release", optional: true
  has_many :error_events, dependent: :delete_all
  has_many :error_issue_days, dependent: :delete_all

  enum :status, { open: "open", resolved: "resolved", ignored: "ignored" }

  validates :fingerprint, presence: true, uniqueness: { scope: :app_record_id }

  # Issues first seen in `release` or any later release of the same app.
  scope :since_release, ->(release) {
    joins(:first_release).where(releases: { app_record_id: release.app_record_id }).where("releases.version >= ?", release.version)
  }

  def payload_sample
    error_events.where.not(payload: nil).order(occurred_at: :desc).first&.payload_hash
  end
end
