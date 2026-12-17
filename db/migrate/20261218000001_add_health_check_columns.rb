# Health-checked deploys: per-app mode/path + outcome timestamps, per-server rollout flag.
class AddHealthCheckColumns < ActiveRecord::Migration[8.1]
  def change
    change_table :app_records, bulk: true do |t|
      t.string :health_check_mode, null: false, default: "auto"
      t.string :health_check_path
      t.datetime :health_check_passed_at
      t.datetime :health_check_applied_at
      t.datetime :health_check_fallback_at
      t.string :health_check_fallback_reason
    end
    add_column :servers, :auto_healthchecks_enabled, :boolean, default: false, null: false
  end
end
