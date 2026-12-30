class CreatePrivateMessages < ActiveRecord::Migration[8.1]
  def change
    create_table :private_messages do |t|
      t.references :sender, null: false, foreign_key: { to_table: :members }, index: false
      t.references :recipient, null: false, foreign_key: { to_table: :members }, index: false
      t.text :body, null: false
      t.string :submission_key, null: false
      t.datetime :read_at
      t.timestamps
      t.index [:sender_id, :recipient_id, :created_at]
      t.index [:recipient_id, :read_at, :created_at]
      t.index [:sender_id, :created_at]
      t.index [:sender_id, :submission_key], unique: true
      t.index :created_at
      t.check_constraint "sender_id <> recipient_id", name: "private_message_pair"
    end

    create_table :message_blocks do |t|
      t.references :member, null: false, foreign_key: true, index: false
      t.references :blocked, null: false, foreign_key: { to_table: :members }
      t.timestamps
      t.index [:member_id, :blocked_id], unique: true
      t.check_constraint "member_id <> blocked_id", name: "private_block_pair"
    end

    # A report has a separate lifetime and can outlast the original.
    create_table :message_reports do |t|
      t.integer :private_message_id, null: false, index: { unique: true }
      t.references :author, null: false, foreign_key: { to_table: :members }
      t.references :reporter, null: false, foreign_key: { to_table: :members }
      t.datetime :sent_at, null: false
      t.text :body, null: false
      t.string :category, null: false
      t.references :reviewer, foreign_key: { to_table: :members }
      t.string :outcome
      t.datetime :resolved_at
      t.timestamps
      t.index :created_at
      t.check_constraint "author_id <> reporter_id", name: "message_report_pair"
      t.check_constraint "reviewer_id NOT IN (author_id, reporter_id)", name: "independent_message_reviewer"
      t.check_constraint "outcome IN ('handled', 'dismissed')", name: "message_review_outcome"
    end
  end
end
