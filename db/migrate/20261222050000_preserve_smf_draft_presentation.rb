class PreserveSmfDraftPresentation < ActiveRecord::Migration[8.1]
  def up
    add_column :drafts, :smf_presentation, :text
  end

  def down
    if select_value("SELECT COUNT(*) FROM drafts WHERE smf_presentation IS NOT NULL").positive?
      raise ActiveRecord::IrreversibleMigration, "Restore a pre-upgrade backup to retain original SMF draft presentation."
    end

    execute "ALTER TABLE drafts DROP COLUMN smf_presentation"
  end
end
