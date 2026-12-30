class StoreImportedAccountFields < ActiveRecord::Migration[8.1]
  def change
    add_column :archive_identities, :stored_account_fields, :text
    add_column :archive_identities, :standing_review_required, :boolean, null: false, default: false
    add_index :archive_identities, [:standing_review_required, :claimed_at, :id], name: "index_archive_standing_queue"
  end
end
