class CreateAlertMails < ActiveRecord::Migration[8.1]
  def change
    create_table :alert_mails do |t|
      t.references :member, null: false, foreign_key: { on_delete: :cascade }, index: { unique: true }
      t.string :frequency, null: false, default: "off"
      t.string :address_digest, null: false
      t.string :nonce, null: false
      t.integer :through_id, null: false, default: 0
      t.integer :batch_end
      t.datetime :due_at
      t.string :lease
      t.integer :failures, null: false, default: 0
      t.datetime :bounced_at
      t.timestamps
      t.index :due_at
      t.check_constraint "frequency IN ('off', 'hourly', 'daily')"
      t.check_constraint "bounced_at IS NULL OR frequency = 'off'"
    end
  end
end
