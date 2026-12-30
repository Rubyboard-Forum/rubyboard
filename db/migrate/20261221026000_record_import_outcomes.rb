class RecordImportOutcomes < ActiveRecord::Migration[8.1]
  def change
    add_column :move_receipts, :outcomes, :json, null: false, default: {}
  end
end
