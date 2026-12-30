class CreateMailBudgets < ActiveRecord::Migration[8.1]
  def change
    create_table :mail_budgets, id: false do |t|
      t.string :month, null: false, primary_key: true
      t.integer :attempts, null: false, default: 0
    end
  end
end
