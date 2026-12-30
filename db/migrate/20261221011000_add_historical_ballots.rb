class AddHistoricalBallots < ActiveRecord::Migration[8.1]
  def change
    add_column :polls, :historical_guest_voters, :integer
    add_column :polls, :historical_max_choices, :integer
    create_table :historical_poll_votes do |t|
      t.references :poll, null: false, foreign_key: { on_delete: :cascade }, index: false
      t.references :member, null: false, foreign_key: true
      t.integer :choice, null: false
      t.check_constraint "choice BETWEEN 1 AND 255", name: "historical_poll_choice_range"
      t.index %i[poll_id member_id choice], unique: true, name: "unique_historical_poll_choice"
    end
  end
end
