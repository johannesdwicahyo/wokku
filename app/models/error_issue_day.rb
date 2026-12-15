# Per-day event count for an ErrorIssue (the sparkline).
class ErrorIssueDay < ApplicationRecord
  belongs_to :error_issue
end
