require_relative "../board_transfer/counter"

module BoardMove
  # An absent count is valid on older transfers. Check the original type
  # before writing to a narrower column, even if the native SQL mode is lax.
  class FileDownloads
    TYPES = %w[attachment image draft_file mail_file].freeze

    def self.read(row)
      value = row.fetch("downloads", 0)
      raise Invalid, "Invalid attachment download count" unless BoardTransfer::Counter.valid?(value)
      value
    end

    # Legacy sealed headers omit this value. Preserve their exact list of
    # signed fields and include the counter in the digest whenever present.
    def self.header_fields(data, keys)
      return keys unless data.is_a?(Hash) && data.key?("downloads")
      read(data)
      keys + ["downloads"]
    end

    def initialize(db, engine)
      @name = engine.start_with?("phpbb") ? "download_count" : "downloads"
      column = db.query("SHOW COLUMNS FROM {prefix}attachments").rows.find { |name, _| name == @name }
      @limit = BoardTransfer::Counter.limit(column[1]) if column
    end

    def select_column(joined: false)
      return "0" unless @limit
      joined ? "a.#{@name}" : @name
    end

    def fields(row)
      value = self.class.read(row)
      if value > (@limit || 0)
        raise Invalid, "Download count does not fit attachments.#{@name}. Check the destination before retrying"
      end
      @limit ? { @name => value } : {}
    end
  end
end
