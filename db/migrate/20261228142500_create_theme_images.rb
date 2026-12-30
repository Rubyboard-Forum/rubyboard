class CreateThemeImages < ActiveRecord::Migration[8.1]
  def change
    create_table :theme_images do |t|
      t.references :board_extension, null: false, foreign_key: { on_delete: :cascade }, index: false
      t.string :slot, null: false
      t.binary :data, null: false
      t.string :digest, null: false
      t.index [:board_extension_id, :slot], unique: true
    end
  end
end
