class KeepPrivateEarlierName < ActiveRecord::Migration[8.1]
  def change
    # A prior name recovered from PHP history is separate from the public byline.
    add_column :archive_identities, :earlier_name, :text
  end
end
