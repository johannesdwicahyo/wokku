# Index row for one uploaded gzip NDJSON log block (the bytes live in the
# control-plane log store at `path`).
class LogBlock < ApplicationRecord
  belongs_to :app_record
  belongs_to :server

  validates :started_at, :ended_at, :path, :sha256, presence: true
end
