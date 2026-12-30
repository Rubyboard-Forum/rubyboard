class AddDailyRegistrationLimit < ActiveRecord::Migration[8.1]
  def change
    add_column :registration_settings, :daily_limit, :integer, null: false, default: 0
    add_check_constraint :registration_settings, "daily_limit >= 0", name: "nonnegative_daily_registration_limit"

    create_table :registration_counts, id: false do |t|
      t.date :day, null: false, primary_key: true
      t.integer :registrations, null: false, default: 0
    end
  end
end
