# Numeric DSN project id: @sentry/node only accepts digits in the DSN path.
class AddErrorsProjectId < ActiveRecord::Migration[8.1]
  def up
    execute "CREATE SEQUENCE app_records_errors_project_id_seq"
    # A volatile default is evaluated per row, so this also backfills.
    add_column :app_records, :errors_project_id, :bigint, null: false,
      default: -> { "nextval('app_records_errors_project_id_seq')" }
    execute "ALTER SEQUENCE app_records_errors_project_id_seq OWNED BY app_records.errors_project_id"
    add_index :app_records, :errors_project_id, unique: true
  end

  def down
    remove_column :app_records, :errors_project_id # drops the owned sequence too
  end
end
