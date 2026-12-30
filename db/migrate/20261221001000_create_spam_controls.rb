class CreateSpamControls < ActiveRecord::Migration[8.1]
  def change
    create_table :spam_settings do |t|
      t.boolean :enabled, null: false, default: true
      t.boolean :signup_honeypot, null: false, default: true
      t.integer :signup_attempts, null: false, default: 20
      t.integer :new_member_days, null: false, default: 7
      t.integer :new_member_posts, null: false, default: 3
      t.integer :new_member_links, null: false, default: 2
      t.boolean :repeat_post_review, null: false, default: true
      t.integer :new_contact_limit, null: false, default: 5
      t.boolean :repeated_messages, null: false, default: true
      t.integer :new_chat_limit, null: false, default: 6
      t.text :email_domains, null: false, default: ""
      t.text :domains, null: false, default: ""
      t.text :phrases, null: false, default: ""
      t.integer :lock_version, null: false, default: 0
      t.timestamps
      t.check_constraint "id = 1", name: "single_spam_settings_row"
    end

    create_table :spam_activities, id: false do |t|
      t.date :day, null: false
      t.string :surface, null: false
      t.string :signal, null: false
      t.integer :total, null: false, default: 1
      t.index %i[day surface signal], unique: true, name: "spam_activity_by_day"
    end
    add_column :post_reviews, :spam_signal, :string
  end
end
