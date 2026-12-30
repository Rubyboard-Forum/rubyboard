module BoardMove
  # The mail key belongs only to a mail_item. A one-to-one message or a
  # public post with the same numeric id is never an alternative parent.
  module MailFile
    module_function

    def validate!(row)
      unless %w[id mail].all? { |key| row[key].is_a?(Integer) && row[key].between?(1, 2**63 - 1) }
        raise Invalid, "Invalid private file or letter ID"
      end
      unless row["name"].is_a?(String) && row["name"].valid_encoding? && row["name"].bytesize.between?(1, 1024)
        raise Invalid, "Invalid private filename"
      end
      comment = row["comment"]
      unless comment.nil? || (comment.is_a?(String) && comment.valid_encoding? && comment.bytesize <= 65_535)
        raise Invalid, "Invalid private file comment"
      end
      time = row["time"]
      unless time.nil? || (time.is_a?(Integer) && time.between?(0, 2**32 - 1))
        raise Invalid, "Invalid private file timestamp"
      end
      raise Invalid, "Invalid private file state" unless [true, false].include?(row["released"])
      row
    end
  end
end
