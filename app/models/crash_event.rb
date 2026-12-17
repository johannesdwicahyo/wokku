class CrashEvent < ApplicationRecord
  UNHEALTHY_REASON = "stopped answering its health check".freeze

  belongs_to :app_record
  scope :recent, -> { order(exited_at: :desc) }

  # Owner-facing cause, nil when the exit code is all we know.
  def reason
    return "OOM" if oom_killed
    UNHEALTHY_REASON if unhealthy
  end

  # Alert line for an app_crashed notification; context "reason" => "unhealthy"
  # comes from a die event (or the crash poll) flagged by the health check.
  def self.alert_message(app_name, context)
    context.to_h.stringify_keys["reason"] == "unhealthy" ? "#{app_name} has crashed: it #{UNHEALTHY_REASON}" : "#{app_name} has crashed"
  end
end
