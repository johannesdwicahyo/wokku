require "zlib"
require "stringio"

# One stored sample of an ErrorIssue; the payload is gzip JSON in a bytea.
class ErrorEvent < ApplicationRecord
  belongs_to :error_issue
  belongs_to :app_record

  validates :event_id, :occurred_at, :received_at, presence: true

  def self.encode(hash)
    Zlib.gzip(JSON.generate(hash, max_nesting: false))
  end

  def payload_hash
    JSON.parse(Zlib.gunzip(payload), max_nesting: false) if payload
  end
end
