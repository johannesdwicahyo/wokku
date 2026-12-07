class AddStorageFolderColumnsToAppRecords < ActiveRecord::Migration[8.1]
  def change
    add_column :app_records, :storage_mounts_ignored, :jsonb, default: [], null: false
    add_column :app_records, :storage_mount_sources, :jsonb, default: {}, null: false
    add_column :app_records, :volumes_checked_image, :string
  end
end
