require "set"
require_relative "mail_details"

module BoardMove
  # The private envelope names each historical addressee. A header alone
  # never gives anyone access. Only explicit, retained copies may be opened.
  module MailItem
    MAX_RECIPIENTS = 4096
    MAX_BODY = 100_000
    MAX_LABELS = 32
    MAX_LABEL_LENGTH = 100
    SHARED_FIELDS = %w[type id sender time body subject imported_until details].freeze
    DIRECT_FIELDS = (SHARED_FIELDS + %w[recipient read read_at]).freeze
    ENVELOPE_FIELDS = (SHARED_FIELDS + %w[sent recipients groups sent_labels sent_state]).freeze
    COPY_FLAGS = %w[via_group replied forwarded forwarded_message].freeze
    COPY_METADATA = (COPY_FLAGS + %w[inbox labels state]).freeze

    COPY_FIELDS = (COPY_METADATA + %w[member blind kept read read_at]).freeze

    def self.adapter(db, engine)
      case engine
      when "smf20", "smf21"
        require_relative "smf_mail"
        SmfMail.new(db, engine)
      when "mybb18"
        require_relative "mybb_mail"
        MybbMail.new(db, engine)
      when "phpbb30", "phpbb31", "phpbb32", "phpbb33"
        require_relative "phpbb_mail"
        PhpbbMail.new(db, engine)
      else
        raise Invalid, "Unsupported message profile"
      end
    end

    def self.expand(row)
      return row if row["type"] == "mail_item"
      unless row["type"] == "message" && (row.keys - DIRECT_FIELDS).empty? &&
          id?(row["recipient"]) && [true, false].include?(row["read"])
        raise Invalid, "Use a mail item for private delivery metadata"
      end
      row.slice(*SHARED_FIELDS).merge("sent" => true, "recipients" => [
        { "member" => row.fetch("recipient"), "blind" => false, "kept" => true, "read" => row.fetch("read") }.merge(row.slice("read_at"))
      ])
    end

    def self.direct?(row)
      copies = row.fetch("recipients")
      copy = copies.first
      return false if row.key?("groups") || row.key?("sent_labels") || row.key?("sent_state") || copies.size != 1
      return false if COPY_METADATA.any? { |key| copy.key?(key) }
      row.fetch("sent") && copies.size == 1 && copy.fetch("kept") && !copy.fetch("blind") &&
        copy.fetch("member") != row.fetch("sender")
    end

    def self.validate!(row)
      MailDetails.validate!(row["details"]) if row.key?("details")
      raise Invalid, "Unexpected mail fields" unless (row.keys - ENVELOPE_FIELDS).empty?
      raise Invalid, "Invalid message ID" unless id?(row["id"]) && id?(row["sender"])
      time, text, copies = row.values_at("time", "body", "recipients")
      raise Invalid, "Invalid message time" unless time.is_a?(Integer) && time.between?(0, 4_294_967_295)
      unless text.is_a?(String) && text.valid_encoding? && text.length <= MAX_BODY && !text.strip.empty? && !text.include?("\0")
        raise Invalid, "Missing, invalid or oversized message body"
      end
      groups = row.fetch("groups", [])
      validate_groups!(groups) if row.key?("groups")
      if row.key?("sent_labels")
        raise Invalid, "No sender copy for these folders" unless row["sent"] == true
        validate_labels!(row["sent_labels"])
      end
      unless [true, false].include?(row["sent"]) && copies.is_a?(Array) &&
          copies.size.between?(groups.empty? ? 1 : 0, MAX_RECIPIENTS)
        raise Invalid, "Invalid sender copy or recipient count"
      end

      if row.key?("sent_state")
        raise Invalid, "No sender copy for private status" unless row["sent"]
        validate_state!(row.fetch("sent_state"), time, row.fetch("imported_until", 2**32))
      end
      seen = Set.new
      copies.each do |copy|
        unless copy.is_a?(Hash) && (copy.keys - COPY_FIELDS).empty? && id?(copy["member"]) && seen.add?(copy["member"]) &&
            %w[blind kept read].all? { |key| [true, false].include?(copy[key]) }
          raise Invalid, "Invalid or repeated recipient"
        end
        if copy.key?("read_at")
          stamp = copy["read_at"]
          unless copy["kept"] && copy["read"] && stamp.is_a?(Integer) && stamp.between?(time, 4_294_967_295) &&
              stamp <= Time.now.to_i && (!row.key?("imported_until") || (row["imported_until"].is_a?(Integer) && stamp < row["imported_until"]))
            raise Invalid, "Invalid message read time"
          end
        end
        validate_copy!(copy, groups)
        if copy.key?("state")
          actions = %w[replied forwarded].select { |action| copy[action] }
          validate_state!(copy.fetch("state"), time, row.fetch("imported_until", 2**32), actions: actions)
        end
      end
      raise Invalid, "No retained message copy" unless row["sent"] || copies.any? { |copy| copy["kept"] }
      row
    end

    # An important mark and the last action are separate, owner-only
    # annotations. On received mail an action must agree with the historical
    # delivery marker. Never infer an action or an opening from a date.
    def self.validate_state!(state, time, deadline, actions: nil)
      unless state.is_a?(Hash) && !state.empty? && (state.keys - %w[important action action_at receipt]).empty? &&
          (!state.key?("important") || state["important"] == true) &&
          (!state.key?("receipt") || !actions.nil? && state["receipt"].is_a?(Integer) && [1, 2].include?(state["receipt"])) &&
          (!state.key?("action") || %w[replied forwarded].include?(state["action"])) &&
          (!actions || !state.key?("action") || (actions.include?(state["action"]) && state.key?("action_at")))
        raise Invalid, "Invalid private copy status"
      end
      if state.key?("action_at")
        stamp = state["action_at"]
        unless state.key?("action") && stamp.is_a?(Integer) && stamp.between?([1, time].max, 4_294_967_295) &&
            stamp <= Time.now.to_i && deadline.is_a?(Integer) && stamp < deadline
          raise Invalid, "Invalid private copy action time"
        end
      end
      state
    end

    def self.validate_copy!(copy, groups)
      return unless COPY_METADATA.any? { |key| copy.key?(key) }
      raise Invalid, "Deleted copy has private metadata" unless copy["kept"]
      validate_labels!(copy["labels"]) if copy.key?("labels")
      if copy.key?("inbox") && (copy["inbox"] != false || !copy.key?("labels"))
        raise Invalid, "Invalid inbox placement"
      end
      if COPY_FLAGS.any? { |key| copy.key?(key) && copy[key] != true }
        raise Invalid, "Invalid delivery status"
      end
      if copy["via_group"] && (groups.empty? || !copy["blind"])
        raise Invalid, "Invalid group delivery"
      end
    end

    def self.validate_groups!(groups)
      ids = Set.new
      unless groups.is_a?(Array) && groups.size.between?(1, MAX_RECIPIENTS)
        raise Invalid, "Invalid group header"
      end
      groups.each do |group|
        unless group.is_a?(Hash) && [true, false].include?(group["blind"]) && (group.keys - %w[id name blind retired]).empty?
          raise Invalid, "Invalid group address"
        end
        if group.key?("name") && !plain_name?(group["name"], 255)
          raise Invalid, "Invalid group address name"
        end
        if group.key?("retired")
          unless group["retired"] == true && !group.key?("id") && group.key?("name")
            raise Invalid, "Invalid retired group header"
          end
        elsif !id?(group["id"]) || !ids.add?(group["id"])
          raise Invalid, "Invalid or duplicate mail group"
        end
      end
    end

    def self.validate_labels!(labels)
      unless labels.is_a?(Array) && labels.size.between?(1, MAX_LABELS) && labels.uniq.size == labels.size &&
          labels.all? { |name| plain_name?(name, MAX_LABEL_LENGTH) }
        raise Invalid, "Invalid private folder labels"
      end
    end

    def self.plain_name?(name, limit)
      name.is_a?(String) && name.valid_encoding? && name.length.between?(1, limit) &&
        name == name.strip && !name.match?(/[[:cntrl:]]/) && name.match?(/[^[:space:]]/)
    end

    def self.remap(row)
      copies = row.fetch("recipients").map do |copy|
        copy.merge("member" => yield(copy.fetch("member")), "read" => copy.fetch("kept") && copy.fetch("read"))
      end
      row.merge("sender" => yield(row.fetch("sender")), "recipients" => copies)
    end

    def self.id?(value) = value.is_a?(Integer) && value.between?(1, 2**63 - 1)
  end
end
