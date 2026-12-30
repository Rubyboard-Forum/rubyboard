class AddImportedMessageHistory < ActiveRecord::Migration[8.1]
  def change
    add_column :private_messages, :imported_until, :datetime
    add_column :private_messages, :read_time_unknown, :boolean, null: false, default: false
    add_index :private_messages, :imported_until, where: "imported_until IS NOT NULL"
  end
end
