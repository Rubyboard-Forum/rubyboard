class CreatePostSearchIndex < ActiveRecord::Migration[8.1]
  def up
    # Rails dumps SQLite virtual tables, but not triggers. PostSearch installs
    # the triggers and indexes existing posts on the first text search.
    if connection.adapter_name == "PostgreSQL"
      create_table :post_search_index, primary_key: :post_id, id: :bigint, default: nil do |t|
        t.text :title, :body, null: false
        t.virtual :document, type: :tsvector, stored: true, as: <<~SQL.squish
          to_tsvector('simple'::regconfig, regexp_replace(title || ' ' || body, '[^[:alnum:]]+', ' ', 'g'))
        SQL
        t.index :document, using: :gin, name: "post_search_document"
      end
    else
      create_virtual_table :post_search_index, :fts5, %w[title body]
    end
  end

  def down
    return drop_table(:post_search_index) if connection.adapter_name == "PostgreSQL"

    execute "DROP TRIGGER IF EXISTS index_new_post"
    execute "DROP TRIGGER IF EXISTS index_changed_post"
    execute "DROP TRIGGER IF EXISTS unindex_deleted_post"
    execute "DROP TRIGGER IF EXISTS index_changed_topic_title"
    drop_virtual_table :post_search_index, :fts5, %w[title body]
  end
end
