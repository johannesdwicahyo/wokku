class AddErrorsColumns < ActiveRecord::Migration[8.1]
  def up
    add_column :app_records, :errors_public_key, :string, limit: 32
    add_column :app_records, :errors_month, :string, limit: 7
    add_column :app_records, :errors_monthly_count, :integer, null: false, default: 0
    add_column :app_records, :errors_email_enabled, :boolean, null: false, default: true
    execute "UPDATE app_records SET errors_public_key = encode(gen_random_bytes(16), 'hex')"
    add_index :app_records, :errors_public_key, unique: true

    add_column :servers, :wokkud_errors_enabled, :boolean, default: false, null: false
    add_column :servers, :errors_host, :string
    add_column :servers, :errors_status, :jsonb
    add_column :servers, :errors_status_at, :datetime
  end

  def down
    remove_column :servers, :errors_status_at
    remove_column :servers, :errors_status
    remove_column :servers, :errors_host
    remove_column :servers, :wokkud_errors_enabled
    remove_column :app_records, :errors_email_enabled
    remove_column :app_records, :errors_monthly_count
    remove_column :app_records, :errors_month
    remove_column :app_records, :errors_public_key
  end
end
