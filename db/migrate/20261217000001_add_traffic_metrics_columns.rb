# Request classes + latency histogram per 5-minute bucket, and the cumulative
# state Apps::TrafficTracker diffs against.
class AddTrafficMetricsColumns < ActiveRecord::Migration[8.1]
  def change
    change_table :request_aggregates, bulk: true do |t|
      t.integer :count_2xx, null: false, default: 0
      t.integer :count_3xx, null: false, default: 0
      t.integer :duration_buckets, array: true, null: false, default: []
      t.float :duration_sum, default: 0.0
      t.boolean :asleep_or_waking, default: false
      t.boolean :gap, default: false
    end
    change_table :app_records, bulk: true do |t|
      t.boolean :traffic_alerts_enabled, default: true
      t.datetime :woke_at
      t.jsonb :traffic_seen
      t.datetime :traffic_seen_at
    end
    add_column :servers, :traffic_alerts_enabled, :boolean, default: false
  end
end
