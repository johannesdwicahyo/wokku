class CreateAppTrafficAlerts < ActiveRecord::Migration[8.1]
  def change
    create_table :app_traffic_alerts, id: :uuid do |t|
      t.references :app_record, type: :uuid, null: false, foreign_key: { on_delete: :cascade }, index: false
      t.string :kind, null: false
      t.datetime :opened_at, null: false
      t.datetime :closed_at
      t.datetime :notified_at
      t.jsonb :trigger, null: false, default: {}
      t.timestamps
    end
    add_index :app_traffic_alerts, [ :app_record_id, :kind ], unique: true, where: "closed_at IS NULL",
      name: "index_app_traffic_alerts_one_open_per_kind"
    add_index :app_traffic_alerts, [ :app_record_id, :opened_at ]
  end
end
