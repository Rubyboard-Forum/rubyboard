require_relative "mail_item"

module BoardMove
  # The limit applies to a physical JSON line. A valid group delivery can
  # exceed it because each person can have 32 different private labels.
  # Keep the header and its address lists consecutive and covered by the
  # package checksum. The importer sees one complete envelope or nothing.
  module MailParts
    BATCH = 48
    LISTS = %w[groups recipients].freeze

    def self.write(record)
      row = JSON.parse(JSON.generate(record), max_nesting: 5, allow_duplicate_key: false)
      MailItem.validate!(row)
      counts = LISTS.to_h { |name| [name, row.fetch(name, []).size] }
      yield row.except(*LISTS).merge("type" => "mail_header", "sizes" => counts)
      LISTS.each do |name|
        row.fetch(name, []).each_slice(BATCH).with_index do |items, index|
          yield type: "mail_part", id: row.fetch("id"), list: name, index: index, items: items
        end
      end
    end

    def self.read(header)
      sizes = header.fetch("sizes")
      unless sizes.is_a?(Hash) && sizes.keys.sort == LISTS && (header.keys & LISTS).empty?
        raise Invalid, "Invalid mail part sizes"
      end
      row = header.except("sizes").merge("type" => "mail_item")
      LISTS.each do |name|
        count = sizes.fetch(name)
        unless count.is_a?(Integer) && count.between?(0, MailItem::MAX_RECIPIENTS)
          raise Invalid, "Invalid mail part count"
        end
        next if name == "groups" && count.zero?
        entries = row[name] = []
        while entries.size < count
          part = yield
          expected = [BATCH, count - entries.size].min
          unless part.is_a?(Hash) && part.keys.sort == %w[id index items list type] &&
              part["type"] == "mail_part" && part["list"] == name && part["id"].eql?(row.fetch("id")) &&
              part["index"].eql?(entries.size / BATCH) && part["items"].is_a?(Array) && part["items"].size == expected
            raise Invalid, "Missing or out-of-order mail part"
          end
          part["items"].each do |item|
            raise Invalid, "Invalid mail part entry" unless item.is_a?(Hash)
          end
          entries.concat(part["items"])
          if name == "groups"
            MailItem.validate_groups!(part["items"])
          else
            MailItem.validate!(row.merge("recipients" => part["items"], "sent" => true))
          end
        end
      end
      MailItem.validate!(row)
    end
  end
end
