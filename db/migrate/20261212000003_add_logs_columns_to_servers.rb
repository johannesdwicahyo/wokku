class AddLogsColumnsToServers < ActiveRecord::Migration[8.1]
  def change
    add_column :servers, :wokkud_logs_enabled, :boolean, default: false, null: false
    add_column :servers, :logs_status, :jsonb
    add_column :servers, :logs_status_at, :datetime
  end
end
