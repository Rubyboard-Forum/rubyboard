class BindMailReviewsToRestoredCopy < ActiveRecord::Migration[8.1]
  def change
    add_column :imported_mail_files, :review_generation, :string
  end
end
