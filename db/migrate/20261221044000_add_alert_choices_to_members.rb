class AddAlertChoicesToMembers < ActiveRecord::Migration[8.1]
  def change
    add_column :members, :alert_on_mention, :boolean, null: false, default: true
    add_column :members, :alert_on_reply, :boolean, null: false, default: true
    add_column :members, :alert_on_new_topic, :boolean, null: false, default: true
  end
end
