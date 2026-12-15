class CreateErrorIssues < ActiveRecord::Migration[8.1]
  def change
    create_table :error_issues, id: :uuid do |t|
      t.references :app_record, type: :uuid, null: false, foreign_key: { on_delete: :cascade }, index: false
      t.string :fingerprint, null: false
      t.string :title, limit: 500
      t.string :culprit, limit: 500
      t.string :level
      t.string :status, null: false, default: "open"
      t.datetime :resolved_at
      t.datetime :regressed_at
      t.datetime :first_seen_at
      t.datetime :last_seen_at
      t.bigint :event_count, null: false, default: 0
      t.references :first_release, type: :uuid, foreign_key: { to_table: :releases, on_delete: :nullify }, index: false
      t.datetime :last_notified_at
      t.timestamps
    end
    add_index :error_issues, [ :app_record_id, :fingerprint ], unique: true
    add_index :error_issues, [ :app_record_id, :status, :last_seen_at ], order: { last_seen_at: :desc }

    create_table :error_events, id: :uuid do |t|
      t.references :error_issue, type: :uuid, null: false, foreign_key: { on_delete: :cascade }, index: false
      t.references :app_record, type: :uuid, null: false, foreign_key: { on_delete: :cascade }, index: false
      t.string :event_id, limit: 32, null: false
      t.datetime :occurred_at, null: false
      t.datetime :received_at, null: false
      t.string :release
      t.binary :payload
      t.boolean :first, null: false, default: false
      t.datetime :created_at, null: false
    end
    add_index :error_events, [ :app_record_id, :event_id ], unique: true
    add_index :error_events, [ :error_issue_id, :occurred_at ], order: { occurred_at: :desc }

    create_table :error_issue_days, id: false do |t|
      t.references :error_issue, type: :uuid, null: false, foreign_key: { on_delete: :cascade }, index: false
      t.date :day, null: false
      t.integer :count, null: false, default: 0
    end
    add_index :error_issue_days, [ :error_issue_id, :day ], unique: true
  end
end
