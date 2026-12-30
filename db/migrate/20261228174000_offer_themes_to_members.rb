class OfferThemesToMembers < ActiveRecord::Migration[8.1]
  def change
    add_column :board_extensions, :member_choice, :boolean, null: false, default: false
  end
end
