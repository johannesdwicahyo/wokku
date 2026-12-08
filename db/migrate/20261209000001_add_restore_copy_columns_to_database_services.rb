class AddRestoreCopyColumnsToDatabaseServices < ActiveRecord::Migration[8.1]
  def change
    add_column :database_services, :restore_copy_expires_at, :datetime
    # No FK: the source may be deleted before its copy expires.
    add_column :database_services, :restore_copy_source_id, :uuid
    add_index :database_services, :restore_copy_expires_at
    add_index :database_services, :restore_copy_source_id
  end
end
