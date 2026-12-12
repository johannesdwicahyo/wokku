class CreateLogDrains < ActiveRecord::Migration[8.1]
  def change
    create_table :log_drains, id: :uuid do |t|
      t.references :app_record, type: :uuid, null: false, foreign_key: { on_delete: :cascade }
      t.string :kind, null: false
      t.string :url, null: false
      t.text :token
      t.boolean :enabled, null: false, default: true
      t.text :last_error
      t.datetime :last_success_at
      t.timestamps
    end
  end
end
