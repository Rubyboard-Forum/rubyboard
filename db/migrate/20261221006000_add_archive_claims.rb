class AddArchiveClaims < ActiveRecord::Migration[8.1]
  def change
    add_reference :archive_identities, :reviewer, foreign_key: { to_table: :members }
    add_column :archive_identities, :reviewed_at, :datetime
    add_column :archive_identities, :claim_digest, :string
    add_column :archive_identities, :claim_expires_at, :datetime
    add_column :archive_identities, :reviewed_version, :datetime
    add_index :archive_identities, :claim_digest, unique: true
  end
end
