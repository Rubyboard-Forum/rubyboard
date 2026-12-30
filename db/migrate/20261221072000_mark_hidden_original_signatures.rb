class MarkHiddenOriginalSignatures < ActiveRecord::Migration[8.1]
  def change
    # The actual original stays in the existing encrypted signature column.
    add_column :archive_identities, :signature_hidden, :boolean, null: false, default: false
  end
end
