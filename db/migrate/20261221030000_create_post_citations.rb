class CreatePostCitations < ActiveRecord::Migration[8.1]
  def change
    create_table :post_citations do |t|
      t.references :post, null: false, index: false, foreign_key: { on_delete: :cascade }
      t.references :quoted_post, null: false, foreign_key: { to_table: :posts, on_delete: :cascade }
      t.integer :byte_offset, null: false
      t.string :body_sha256, limit: 64, null: false
      t.index [:post_id, :byte_offset], unique: true
      t.check_constraint "byte_offset >= 0", name: "citation_nonnegative_offset"
      t.check_constraint "length(body_sha256) = 64", name: "citation_digest_length"
    end
  end
end
