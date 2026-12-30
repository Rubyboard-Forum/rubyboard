module BoardMove
  # The stock MyBB help rows are evidence. Keep untranslated placeholders,
  # disabled rows and orphaned documents without inferring their meaning.
  module HelpRecord
    KEYS = %w[catalog engine fields id kind language_pack type].freeze
    SECTION = %w[description disporder enabled name usetranslation].freeze
    DOCUMENT = (SECTION + %w[document sid]).sort.freeze
    MAX_ID = 65_535

    def self.validate!(row)
      unless row.is_a?(Hash) && row.keys.all?(String) && row.keys.sort == KEYS &&
          row["type"] == "help_record" && row["engine"] == "mybb18" &&
          text?(row["catalog"], 32) && /\A[0-9a-f]{32}\z/.match?(row["catalog"]) &&
          number?(row["id"], 1, MAX_ID) && %w[section document].include?(row["kind"]) &&
          valid_fields?(row["fields"], row["kind"]) &&
          row["language_pack"] == (row["fields"]["usetranslation"] != 0)
        raise Invalid, "Invalid source help record"
      end
      row
    end

    def self.valid_fields?(fields, kind)
      keys = kind == "section" ? SECTION : DOCUMENT
      fields.is_a?(Hash) && fields.keys.all?(String) && fields.keys.sort == keys &&
        text?(fields["name"], 480) && fields["name"].length <= 120 &&
        text?(fields["description"], 65_535) && number?(fields["disporder"], 0, MAX_ID) &&
        %w[enabled usetranslation].all? { |key| number?(fields[key], -128, 127) } &&
        (kind == "section" || (number?(fields["sid"], 0, MAX_ID) && text?(fields["document"], 65_535)))
    end

    def self.number?(value, min, max)
      value.is_a?(Integer) && value.between?(min, max)
    end

    def self.text?(text, limit)
      text.is_a?(String) && text.bytesize <= limit && text.valid_encoding? &&
        (text.encoding == Encoding::UTF_8 || text.ascii_only?)
    end
    private_class_method :valid_fields?, :number?, :text?
  end
end
