class AddGithubInstallationIdToAppRecords < ActiveRecord::Migration[8.1]
  def change
    add_column :app_records, :github_installation_id, :bigint
    add_index :app_records, :github_installation_id
  end
end
