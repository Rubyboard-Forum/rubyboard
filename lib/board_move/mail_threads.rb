require_relative "mail_item"

module BoardMove
  # The head is the first letter in a thread, not necessarily the letter
  # being answered. Direct letters and archived envelopes have independent IDs.
  class MailThreads
    KIND = "mail_thread".freeze
    TYPES = %w[message mail_item].freeze
    attr_reader :links

    def initialize
      @dates = {}
      @links = {}
    end

    def observe(row)
      if row["type"] == KIND
        child = row.values_at("letter_type", "letter")
        root = row.values_at("root_type", "root")
        unless row.keys.sort == %w[letter letter_type root root_type type] && child != root &&
            [child, root].all? { |type, id| TYPES.include?(type) && MailItem.id?(id) }
          raise Invalid, "Invalid private conversation link"
        end
        raise Invalid, "Repeated private conversation link" if links.key?(child)
        links[child.freeze] = root.freeze
      elsif TYPES.include?(row["type"])
        key = row.values_at("type", "id")
        if @dates.key?(key)
          raise Invalid, row["type"] == "message" ? "Duplicate direct message" : "Duplicate mail item"
        end
        @dates[key] = row["time"]
      end
    end

    def verify!
      links.each do |child, root|
        if links.key?(root) || !@dates[root].is_a?(Integer) || !@dates[child].is_a?(Integer) || @dates[root] > @dates[child]
          raise Invalid, "Missing, chained or later private conversation root"
        end
      end
      @dates = nil
      links.freeze
    end

    def self.write(package, child, root)
      package.add(KIND, letter_type: child.first, letter: child.last, root_type: root.first, root: root.last)
    end
  end
end
