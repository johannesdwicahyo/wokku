# One GitHub App installation per Wokku user, enforced by the DB (the
# callback's "held by another user" check can race).
class UniqueUsersGithubInstallationId < ActiveRecord::Migration[8.1]
  def change
    remove_index :users, :github_installation_id
    add_index :users, :github_installation_id, unique: true, where: "github_installation_id IS NOT NULL"
  end
end
