class CreateImportedSiteSettings < ActiveRecord::Migration[8.1]
  def change
    create_table :imported_site_settings do |t|
      t.string :source, null: false, index: { unique: true }
      t.string :engine, null: false
      t.text :fields, null: false
      t.timestamps
    end
  end
end
