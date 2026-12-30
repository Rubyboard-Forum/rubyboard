require_relative "mail_item"

module BoardMove
  # The owner and decoded label identify a folder. A declaration gives
  # the owner no rights to any letters, including those filed under it.
  module MailFolderRecord
    def self.validate!(row)
      unless row.is_a?(Hash) && row.size == 3 && row["type"] == "mail_folder" &&
          MailItem.id?(row["member"]) && row.key?("name")
        raise Invalid, "Invalid private folder declaration"
      end
      MailItem.validate_labels!([row["name"]])
      row.fetch("name")
    end
  end
end
