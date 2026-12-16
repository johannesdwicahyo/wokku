# One open/closed episode of abnormal traffic for an app (5xx rate or latency).
# Written by the traffic alert evaluator; never an Incident. The partial unique
# index guarantees at most one open alert per (app, kind).
class AppTrafficAlert < ApplicationRecord
  KINDS = %w[errors_high slow].freeze

  belongs_to :app_record

  validates :kind, inclusion: { in: KINDS }
  validates :opened_at, presence: true

  scope :open, -> { where(closed_at: nil) }

  def self.open_for(app, kind)
    open.find_by(app_record_id: app.id, kind: kind)
  end
end
