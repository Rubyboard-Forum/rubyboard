class ScopeOpenReportsToOriginalForum < ActiveRecord::Migration[8.1]
  def up
    add_index :reports, %i[post_id reporter_id forum_id], unique: true,
      where: "resolved_at IS NULL", name: "unique_open_post_report_in_forum"
    remove_index :reports, name: "unique_open_post_report"
  end

  def down
    add_index :reports, %i[post_id reporter_id], unique: true,
      where: "resolved_at IS NULL", name: "unique_open_post_report"
    remove_index :reports, name: "unique_open_post_report_in_forum"
  end
end
