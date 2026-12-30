class CreateBoardSettings < ActiveRecord::Migration[8.1]
  def change
    create_table :board_settings do |t|
      t.string :name, null: false, default: "RubyBoard"
      t.string :tagline, null: false, default: "Community forums"
      t.text :announcement, null: false, default: ""
      t.string :time_zone, null: false, default: "UTC"
      t.integer :topics_per_page, null: false, default: 30
      t.integer :posts_per_page, null: false, default: 10
      t.integer :lock_version, null: false, default: 0
      t.timestamps

      t.check_constraint "id = 1", name: "single_board_settings_row"
      t.check_constraint "topics_per_page BETWEEN 1 AND 100 AND posts_per_page BETWEEN 1 AND 100",
        name: "valid_board_page_sizes"
    end
  end
end
