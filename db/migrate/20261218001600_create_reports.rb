class CreateReports < ActiveRecord::Migration[8.1]
  def change
    create_table :reports do |t|
      # Retain the original context independently of post edits, moves and removal.
      t.integer :post_id, null: false, index: true
      t.references :forum, null: false, foreign_key: true
      t.references :reporter, null: false, foreign_key: { to_table: :members }
      t.references :author, null: false, foreign_key: { to_table: :members }
      t.references :assignee, foreign_key: { to_table: :members }
      t.string :category, null: false
      t.text :details
      t.datetime :resolved_at
      t.datetime :warning_read_at
      t.timestamps
      t.index [:post_id, :reporter_id], unique: true, where: "resolved_at IS NULL", name: "unique_open_post_report"
      t.check_constraint "author_id != reporter_id", name: "cannot_report_self"
      t.check_constraint "assignee_id NOT IN (author_id, reporter_id)", name: "independent_assignee"
    end

    create_table :report_evidences do |t|
      t.references :report, null: false, index: { unique: true }, foreign_key: { on_delete: :cascade }
      t.text :body, null: false
      t.text :title, null: false
      t.integer :revision, null: false
      t.datetime :expires_at, null: false, index: true
      t.timestamps
    end

    create_table :report_events do |t|
      t.references :report, null: false, foreign_key: { on_delete: :cascade }
      t.references :actor, null: false, foreign_key: { to_table: :members }
      t.string :kind, null: false
      t.text :staff_note
      t.timestamps
    end

    create_table :report_resolutions do |t|
      t.references :report, null: false, index: { unique: true }, foreign_key: { on_delete: :cascade }
      t.references :resolver, null: false, foreign_key: { to_table: :members }
      t.string :disposition, null: false
      t.text :reason, null: false
      t.timestamps
      t.check_constraint "disposition IN ('warning','handled','dismissed')", name: "report_disposition"
    end

    create_table :report_appeals do |t|
      t.references :report, null: false, index: { unique: true }, foreign_key: { on_delete: :cascade }
      t.text :statement, null: false
      t.references :reviewer, foreign_key: { to_table: :members }
      t.string :outcome
      t.text :review_reason
      t.datetime :reviewed_at
      t.timestamps
      t.check_constraint "outcome IN ('upheld','overturned')", name: "appeal_outcome"
    end
  end
end
