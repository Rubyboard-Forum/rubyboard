class AddRegistrationQuestions < ActiveRecord::Migration[8.1]
  def change
    add_column :registration_settings, :approval_question, :string, null: false, default: ""

    create_table :registration_answers do |t|
      t.references :member, null: false, index: { unique: true }, foreign_key: { on_delete: :cascade }
      t.string :question, null: false
      t.text :body, null: false
    end
  end
end
