class AddMigrationHistory < ActiveRecord::Migration[8.1]
  def change
    add_column :polls, :historical_counts, :json
    create_table :archive_identities do |t|
      t.references :member, null: false, foreign_key: true, index: { unique: true }
      t.text :contact
      t.text :signature
      t.string :status, null: false
      t.datetime :claimed_at
      t.timestamps
    end
  end
end
