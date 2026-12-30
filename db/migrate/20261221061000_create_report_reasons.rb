class CreateReportReasons < ActiveRecord::Migration[8.1]
  def change
    create_table :report_reasons do |t|
      t.string :label, null: false, limit: 100
      t.string :label_key, null: false, index: { unique: true }
      t.boolean :require_details, null: false, default: false
      t.integer :position, null: false, default: 0
      t.boolean :enabled, null: false, default: false
      t.integer :lock_version, null: false, default: 0
      t.bigint :imported_reason_record_id, index: { unique: true }
      t.timestamps
      t.check_constraint "length(label) BETWEEN 1 AND 100", name: "report_reason_label_length"
      t.check_constraint "position BETWEEN 0 AND 65535", name: "report_reason_position"
    end

    add_column :reports, :reason_label, :string, limit: 100
    add_column :reports, :reason_requires_details, :boolean, null: false, default: false
  end
end
