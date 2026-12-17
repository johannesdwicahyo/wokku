# Die events from wokkud flag a container killed by its failing health check.
class AddUnhealthyToCrashEvents < ActiveRecord::Migration[8.1]
  def change
    add_column :crash_events, :unhealthy, :boolean, default: false, null: false
  end
end
