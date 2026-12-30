class ScheduleBoardMaintenance < ActiveRecord::Migration[8.1]
  def change
    add_column :board_settings, :maintenance_starts_at, :datetime
    add_column :board_settings, :maintenance_ends_at, :datetime
    add_check_constraint :board_settings, <<~SQL.squish, name: "valid_board_maintenance_window"
      (maintenance_starts_at IS NULL AND maintenance_ends_at IS NULL)
      OR (maintenance_starts_at IS NOT NULL AND maintenance_ends_at IS NOT NULL
          AND maintenance_starts_at < maintenance_ends_at)
    SQL
  end
end
