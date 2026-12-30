class AddHistoricalReportReopenings < ActiveRecord::Migration[8.1]
  def up
    add_column :imported_histories, :reopened_report_key, :string, limit: 64
    add_column :imported_histories, :reopened_predecessor_key, :string, limit: 64
    add_index :imported_histories, :reopened_report_key, name: "history_reopened_report_key"
    add_index :imported_histories, :reopened_predecessor_key, name: "history_reopened_predecessor_key"
    create_table :historical_report_reopenings do |t|
      t.string :report_key, limit: 64, null: false, index: { unique: true }
      t.string :record_key, limit: 64, null: false
      t.references :imported_history, foreign_key: { on_delete: :nullify }, index: { unique: true }
      t.references :report, foreign_key: { on_delete: :nullify }, index: { unique: true }
      t.references :reopened_by, foreign_key: { to_table: :members, on_delete: :nullify }
      t.timestamps
    end
  end

  def down
    if select_value("SELECT 1 FROM historical_report_reopenings LIMIT 1") ||
        select_value("SELECT 1 FROM imported_histories WHERE reopened_report_key IS NOT NULL LIMIT 1")
      raise ActiveRecord::IrreversibleMigration, "Preserve report reopening evidence before restoring an earlier database."
    end
    drop_table :historical_report_reopenings
    remove_index :imported_histories, name: "history_reopened_report_key"
    remove_index :imported_histories, name: "history_reopened_predecessor_key"
    execute "ALTER TABLE imported_histories DROP COLUMN reopened_report_key"
    execute "ALTER TABLE imported_histories DROP COLUMN reopened_predecessor_key"
  end
end
