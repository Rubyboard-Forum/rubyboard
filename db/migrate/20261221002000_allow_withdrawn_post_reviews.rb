class AllowWithdrawnPostReviews < ActiveRecord::Migration[8.1]
  def up
    remove_check_constraint :post_reviews, name: "valid_review_decision"
    add_check_constraint :post_reviews, "decision IS NULL OR decision IN ('approved','declined','withdrawn')", name: "valid_review_decision"
  end

  def down
    raise ActiveRecord::IrreversibleMigration, "Withdrawn submissions already exist." if select_value("SELECT COUNT(*) FROM post_reviews WHERE decision = 'withdrawn'").positive?
    remove_check_constraint :post_reviews, name: "valid_review_decision"
    add_check_constraint :post_reviews, "decision IS NULL OR decision IN ('approved','declined')", name: "valid_review_decision"
  end
end
