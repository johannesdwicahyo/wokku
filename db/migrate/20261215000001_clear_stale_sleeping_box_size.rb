# Apps resized off the free sleeping preset kept box_size "sleeping"
# (Resources::ApplyChange didn't update the label until 2026-12-15).
# Clear it where web now has a custom shape, matching builder-created apps.
class ClearStaleSleepingBoxSize < ActiveRecord::Migration[8.1]
  def up
    execute <<~SQL
      UPDATE app_records SET box_size = NULL
      WHERE box_size = 'sleeping'
        AND EXISTS (SELECT 1 FROM dyno_allocations d
                    WHERE d.app_record_id = app_records.id
                      AND d.process_type = 'web' AND d.cpu IS NOT NULL)
    SQL
  end

  def down; end
end
