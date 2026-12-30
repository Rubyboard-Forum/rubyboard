class AddPostingControls < ActiveRecord::Migration[8.1]
  def up
    add_column :board_settings, :read_only, :boolean, null: false, default: false
    add_column :board_settings, :review_first_post, :boolean, null: false, default: false
    add_column :board_settings, :links_per_post, :integer, null: false, default: 10
    add_column :board_settings, :posts_per_minute, :integer, null: false, default: 10
    add_column :submissions, :body_digest, :string
    add_index :submissions, [:member_id, :created_at]
  end

  def down
    remove_index :submissions, [:member_id, :created_at]
    execute "ALTER TABLE submissions DROP COLUMN body_digest"
    %w[read_only review_first_post links_per_post posts_per_minute].each do |column|
      execute "ALTER TABLE board_settings DROP COLUMN #{column}"
    end
  end
end
