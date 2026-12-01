class CreateTeamInvitations < ActiveRecord::Migration[8.1]
  def change
    create_table :team_invitations, id: :uuid do |t|
      t.references :team, type: :uuid, null: false, foreign_key: { on_delete: :cascade }
      t.references :user, type: :uuid, null: false, foreign_key: { on_delete: :cascade }
      t.references :invited_by, type: :uuid, null: false, foreign_key: { to_table: :users, on_delete: :cascade }
      t.integer :role, null: false, default: 1
      t.string :token, null: false
      t.datetime :expires_at, null: false
      t.datetime :accepted_at
      t.datetime :declined_at
      t.timestamps
    end
    add_index :team_invitations, :token, unique: true
    # One open invitation per person per team; re-inviting refreshes it.
    add_index :team_invitations, [ :team_id, :user_id ], unique: true,
              where: "accepted_at IS NULL AND declined_at IS NULL",
              name: "index_team_invitations_one_open_per_user"
  end
end
