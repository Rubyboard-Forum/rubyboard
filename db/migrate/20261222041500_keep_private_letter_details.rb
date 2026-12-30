class KeepPrivateLetterDetails < ActiveRecord::Migration[8.1]
  def change
    add_column :private_messages, :source_details, :text
    add_column :imported_messages, :source_details, :text
  end
end
