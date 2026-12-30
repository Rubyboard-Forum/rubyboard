module BoardMove
  # The two MyBB switches are inverted. Preserve their exact source spelling
  # and value so a second move never has to guess which way a flag worked.
  module MemberVisibility
    KIND = "member_visibility"
    BINDING = "native_visibility"
    PHPBB = { "user_allow_viewonline" => 0, "user_allow_viewemail" => 0 }.freeze
    SMF = { "show_online" => 0 }.freeze
    MYBB = { "invisible" => 1, "hideemail" => 1 }.freeze

    def self.private_defaults(engine)
      case engine
      when "mybb18" then MYBB
      when "smf20", "smf21" then SMF
      when "phpbb30", "phpbb31", "phpbb32", "phpbb33" then PHPBB
      else raise Invalid, "Unknown visibility profile"
      end
    end

    def self.validate!(row)
      data = row.fetch("data")
      binding = row["kind"] == BINDING
      engine = binding ? data["engine"] : row["engine"]
      fields = private_defaults(engine).keys
      if binding
        unless data["owner"].is_a?(String) && /\A[0-9a-f]{64}\z/.match?(data["owner"])
          raise Invalid, "Invalid native visibility proof"
        end
        fields += %w[owner engine]
      end
      unless [KIND, BINDING].include?(row["kind"]) && row["table"] == KIND && ENGINES.include?(row["engine"]) &&
          row["original"] == { "member" => row["id"] } && HistoryRecord.id?(row["member"]) &&
          row["time"] == 0 && !row.key?("expires") && data.keys.sort == fields.sort &&
          private_defaults(engine).keys.all? { |key| [0, 1].include?(data[key]) }
        raise Invalid, "Invalid member visibility record"
      end
    end
  end
end
