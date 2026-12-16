# Existing push rules (on-call defaults) also get the traffic alert events.
class AddTrafficEventsToPushNotifications < ActiveRecord::Migration[8.1]
  EVENTS = %w[app_errors_high app_slow app_traffic_recovered].freeze

  def up
    Notification.where(channel: Notification.channels[:push]).find_each do |n|
      n.update_columns(events: (n.events | EVENTS))
    end
  end

  def down; end
end
