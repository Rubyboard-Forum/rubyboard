class AddRegistrationPolicy < ActiveRecord::Migration[8.1]
  def change
    create_table :registration_settings do |t|
      t.string :mode, null: false
      t.check_constraint "id = 1", name: "one_board_policy"
    end

    # Existing verified accounts and non-login demo profiles keep NULL.
    add_column :members, :email_less_status, :string
    add_index :members, :id, where: "email_less_status = 'pending'", name: "pending_registrations"
  end
end
