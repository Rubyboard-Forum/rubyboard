class AddMemberRanks < ActiveRecord::Migration[8.1]
  # SQLite foreign key enforcement can only be toggled outside a transaction.
  disable_ddl_transaction!

  def up
    connection.transaction do
      create_table :ranks do |t|
        t.string :name, null: false
        t.integer :minimum_posts
        t.timestamps
        t.index "LOWER(name)", unique: true, name: "unique_rank_name"
        t.index :minimum_posts, unique: true
        t.check_constraint "minimum_posts IS NULL OR minimum_posts BETWEEN 0 AND 1000000",
          name: "valid_rank_threshold"
      end

      # A separate add_foreign_key rebuilds members on SQLite and can cascade
      # deletes into memberships, votes, follows and alerts. Add it inline.
      type = connection.adapter_name == "PostgreSQL" ? "BIGINT" : "INTEGER"
      execute "ALTER TABLE members ADD COLUMN rank_id #{type} REFERENCES ranks(id) ON DELETE SET NULL"
      add_index :members, :rank_id
    end
  end

  def down
    if connection.adapter_name == "PostgreSQL"
      remove_column :members, :rank_id
      return drop_table(:ranks)
    end

    # Schema loads can create a table-level foreign key. The SQLite adapter
    # removes both that and inline constraints when rebuilding the table.
    connection.disable_referential_integrity do
      raise "Cannot safely rebuild members inside a transaction." unless connection.select_value("PRAGMA foreign_keys").zero?

      connection.transaction do
        remove_column :members, :rank_id
        drop_table :ranks
        connection.check_all_foreign_keys_valid!
      end
    end
  end
end
