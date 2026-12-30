class AddForumNavigation < ActiveRecord::Migration[8.1]
  def change
    add_reference :forums, :parent, foreign_key: { to_table: :forums }
    add_column :topics, :board_pin, :boolean, null: false, default: false

    # Keep the destination of removed posts without keeping their text or author.
    create_table :post_redirects, id: false do |t|
      t.integer :post_id, null: false, primary_key: true
      t.references :topic, null: false, foreign_key: true
    end
  end
end
