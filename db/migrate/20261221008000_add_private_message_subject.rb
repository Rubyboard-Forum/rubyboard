class AddPrivateMessageSubject < ActiveRecord::Migration[8.1]
  def change
    add_column :private_messages, :subject, :text
  end
end
