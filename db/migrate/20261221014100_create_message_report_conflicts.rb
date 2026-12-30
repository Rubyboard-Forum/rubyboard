class CreateMessageReportConflicts < ActiveRecord::Migration[8.1]
  def change
    create_table :message_report_conflicts do |t|
      t.references :message_report, null: false, foreign_key: { on_delete: :cascade }
      t.references :member, null: false, index: false, foreign_key: true
      t.index [:member_id, :message_report_id], unique: true
    end
  end
end
