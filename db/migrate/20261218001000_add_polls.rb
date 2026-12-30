class AddPolls < ActiveRecord::Migration[8.1]
  def change
    create_table :polls do |t|
      t.references :topic, null: false, foreign_key: { on_delete: :cascade }, index: { unique: true }
      t.references :member, null: false, foreign_key: true
      t.string :question, null: false
      t.json :options, null: false
      t.integer :days
      t.datetime :closed_at
      t.timestamps
    end

    create_table :poll_votes do |t|
      t.references :poll, null: false, foreign_key: { on_delete: :cascade }, index: false
      t.references :member, null: false, foreign_key: true
      t.integer :choice, null: false
      t.check_constraint "choice BETWEEN 1 AND 10", name: "poll_choice_range"
      t.index [:poll_id, :member_id], unique: true
      t.timestamps
    end

    add_column :drafts, :poll_question, :text
    add_column :drafts, :poll_options, :text
    add_column :drafts, :poll_days, :text
  end
end
