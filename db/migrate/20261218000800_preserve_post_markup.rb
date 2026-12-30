class PreservePostMarkup < ActiveRecord::Migration[8.1]
  def change
    # Keep old messages literal. Only a new editor starts in Markdown.
    %i[posts drafts post_revisions].each do |table|
      add_column table, :markup, :string, null: false, default: "plain"
    end
  end
end
