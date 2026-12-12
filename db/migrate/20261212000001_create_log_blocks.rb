class CreateLogBlocks < ActiveRecord::Migration[8.1]
  def change
    create_table :log_blocks, id: :uuid do |t|
      t.references :app_record, type: :uuid, null: false, foreign_key: { on_delete: :cascade }, index: false
      t.references :server, type: :uuid, null: false, foreign_key: { on_delete: :cascade }, index: false
      t.datetime :started_at, precision: 3, null: false
      t.datetime :ended_at, precision: 3, null: false
      t.integer :line_count, null: false, default: 0
      t.integer :error_count, null: false, default: 0
      t.bigint :bytes, null: false, default: 0
      t.string :path, null: false
      t.string :sha256, limit: 64, null: false
      t.datetime :created_at, null: false
    end
    add_index :log_blocks, [ :app_record_id, :started_at ], order: { started_at: :desc }
    add_index :log_blocks, [ :server_id, :app_record_id, :started_at, :sha256 ], unique: true, name: "index_log_blocks_uniqueness"
  end
end
