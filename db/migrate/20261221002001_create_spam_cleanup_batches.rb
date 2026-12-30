class CreateSpamCleanupBatches < ActiveRecord::Migration[8.1]
  def change
    create_table :spam_cleanup_batches do |t|
      t.references :actor, null: false, foreign_key: { to_table: :members }
      t.references :member, null: false, foreign_key: true
      t.references :undone_by, foreign_key: { to_table: :members }
      t.datetime :undone_at
      t.datetime :created_at, null: false
    end
    create_table :spam_cleanup_items do |t|
      t.references :spam_cleanup_batch, null: false, foreign_key: true
      t.references :moderation_event, null: false, foreign_key: true, index: { unique: true }
    end
  end
end
