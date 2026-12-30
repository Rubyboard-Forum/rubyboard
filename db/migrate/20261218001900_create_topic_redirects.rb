class CreateTopicRedirects < ActiveRecord::Migration[8.1]
  def change
    create_table :topic_redirects, primary_key: :old_id do |t|
      t.references :topic, null: false, foreign_key: true
      t.timestamps
    end
  end
end
