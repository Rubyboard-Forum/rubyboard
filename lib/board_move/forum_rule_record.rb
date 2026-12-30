require "uri"

module BoardMove
  # The source fields are evidence, not a document to render. The separate
  # presentation is plain text or one reviewed link. Moving a presentation
  # never confers approval to publish it on a second RubyBoard installation.
  module ForumRuleRecord
    FIELDS = %w[engine forum label origin_id original presentation scope type].freeze
    PHPBB = %w[phpbb30 phpbb31 phpbb32 phpbb33].freeze
    PHP_FIELDS = %w[forum_rules forum_rules_bitfield forum_rules_link forum_rules_options forum_rules_uid].freeze
    MY_FIELDS = %w[rules rulestitle rulestype].freeze
    SCOPES = %w[discussion category redirect unknown].freeze
    MODES = %w[forum compose inline page link].freeze
    TEXT_LIMIT = 65_535

    def self.validate!(row)
      unless row.is_a?(Hash) && (row.keys - FIELDS - ["prepared"]).empty? &&
          (FIELDS - row.keys).empty? && row["type"] == "forum_rule" && SCOPES.include?(row["scope"]) &&
          id?(row["origin_id"]) && string?(row["label"], 1024) && original?(row["engine"], row["original"])
        raise Invalid, "Invalid source forum rules"
      end
      if row["scope"] == "discussion"
        unless id?(row["forum"]) && (row["presentation"].nil? || valid_presentation?(row["presentation"])) &&
            (!row.key?("prepared") || valid_presentation?(row["prepared"]))
          raise Invalid, "Invalid forum or proposed rules"
        end
      elsif row["forum"] != 0 || !row["forum"].is_a?(Integer) || !row["presentation"].nil? ||
          row.key?("prepared") || row["engine"] == "rubyboard"
        raise Invalid, "Detached forum rules must remain private"
      end
      row
    end

    def self.valid_presentation?(value)
      return false unless value.is_a?(Hash) && value.keys.all?(String) && value.keys.sort == %w[body link mode title]
      mode, title, body, link = value.values_at("mode", "title", "body", "link")
      return false unless MODES.include?(mode) && string?(title, 200) && !title.match?(/[[:cntrl:]\u2028\u2029]/)
      return false unless string?(body, TEXT_LIMIT) && body.bytesize <= TEXT_LIMIT && !body.match?(/[[:cntrl:]&&[^\r\n\t]]/)
      if mode == "link"
        body.empty? && valid_link?(link)
      else
        link == "" && body.match?(/[^[:space:]]/)
      end
    end

    def self.valid_link?(link)
      return false unless string?(link, 2048) && link.ascii_only? && !link.match?(/[[:space:][:cntrl:]\\]/)
      uri = URI.parse(link)
      uri.is_a?(URI::HTTP) && !uri.userinfo && !uri.host.to_s.empty? && uri.port.between?(1, 65_535) &&
        !uri.host.include?("%")
    rescue URI::InvalidURIError, URI::InvalidComponentError, ArgumentError
      false
    end

    def self.original?(engine, fields)
      return false unless fields.is_a?(Hash) && fields.keys.all?(String)
      case engine
      when *PHPBB
        fields.keys.sort == PHP_FIELDS && native_body?(fields["forum_rules"]) &&
          string?(fields["forum_rules_link"], 255) && string?(fields["forum_rules_uid"], 8) &&
          string?(fields["forum_rules_bitfield"], 255) && fields["forum_rules_options"].is_a?(Integer) &&
          fields["forum_rules_options"].between?(0, 4_294_967_295)
      when "mybb18"
        fields.keys.sort == MY_FIELDS && native_body?(fields["rules"]) && string?(fields["rulestitle"], 200) &&
          fields["rulestype"].is_a?(Integer) && fields["rulestype"].between?(-128, 255)
      when "rubyboard" then fields.empty?
      else false
      end
    end

    def self.id?(value) = value.is_a?(Integer) && value.between?(1, 2**63 - 1)
    def self.native_body?(value) = string?(value, TEXT_LIMIT) && value.bytesize <= TEXT_LIMIT

    def self.string?(value, limit)
      value.is_a?(String) && value.valid_encoding? && (value.encoding == Encoding::UTF_8 || value.ascii_only?) &&
        value.length <= limit
    end
  end
end
