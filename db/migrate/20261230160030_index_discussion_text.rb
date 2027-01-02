class IndexDiscussionText < ActiveRecord::Migration[8.1]
  # In the C locale [^[:alnum:]] also strips letters from café and 東京.
  SEPARATORS = '[[:space:][:punct:]\u2000-\u206f]+'

  def up
    return unless connection.adapter_name == "PostgreSQL"

    replace_document(SEPARATORS)
    add_index :post_search_index, vector("body", SEPARATORS),
      using: :gin, name: "index_post_search_text"
  end

  def down
    return unless connection.adapter_name == "PostgreSQL"

    remove_index :post_search_index, name: "index_post_search_text"
    replace_document("[^[:alnum:]]+")
  end

  private

  def replace_document(separators)
    # Only the derived tsvector and its index change. Keep the indexed posts.
    remove_column :post_search_index, :document
    add_column :post_search_index, :document, :virtual, type: :tsvector, stored: true,
      as: vector("title || ' ' || body", separators)
    add_index :post_search_index, :document, using: :gin, name: "post_search_document"
  end

  def vector(text, separators)
    "to_tsvector('simple'::regconfig, regexp_replace(#{text}, '#{separators}', ' ', 'g'))"
  end
end
