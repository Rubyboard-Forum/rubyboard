class AddAbuseContact < ActiveRecord::Migration[8.1]
  def change
    add_column :board_settings, :abuse_contact_email, :string, limit: 254, null: false, default: ""
  end
end
