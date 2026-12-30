module BoardMove
  # Read-only evidence. Predicates, folder numbers and account references
  # belong to the old installation. Even unknown codes stay inert.
  class PhpbbInboxRules
    SMALL = 0..16_777_215
    LARGE = 0..4_294_967_295
    SIGNED = -2_147_483_648..2_147_483_647
    USER_IDS = { "phpbb30" => SMALL, "phpbb31" => SMALL, "phpbb32" => LARGE, "phpbb33" => LARGE }.freeze
    CODES = %w[rule_check rule_connection rule_group_id rule_action].freeze
    FIELDS = %w[rule_check rule_connection rule_string rule_user_id rule_group_id rule_action rule_folder_id].freeze
    KEYS = (FIELDS + ["user_message_rules"]).sort.freeze
    PAGE = 250

    def self.validate!(fields, engine)
      ids = USER_IDS[engine]
      unless ids && fields.is_a?(Hash) && fields.keys.all?(String) && fields.keys.sort == KEYS
        raise Invalid, "Invalid phpBB inbox rule fields"
      end
      text = fields["rule_string"]
      flag = fields["user_message_rules"]
      unless text.is_a?(String) && text.bytesize <= 1020 && text.valid_encoding? &&
          (text.encoding == Encoding::UTF_8 || text.ascii_only?) && text.length <= 255 &&
          CODES.all? { |key| fields[key].is_a?(Integer) && SMALL.cover?(fields[key]) } &&
          fields["rule_folder_id"].is_a?(Integer) && SIGNED.cover?(fields["rule_folder_id"]) &&
          fields["rule_user_id"].is_a?(Integer) && ids.cover?(fields["rule_user_id"]) &&
          (flag.nil? || (flag.is_a?(Integer) && flag.between?(0, 255)))
        raise Invalid, "Invalid phpBB inbox rule values"
      end
      fields
    end

    def initialize(db, engine, issue:)
      raise Invalid, "Unsupported phpBB inbox profile" unless USER_IDS.key?(engine)
      @db, @engine, @issue = db, engine, issue
    end

    def each(members:)
      return enum_for(__method__, members: members) unless block_given?
      return unless @db.table_names.include?("privmsgs_rules")
      unless rule_schema?
        @issue.call("inbox_record", 0, "Unsupported phpBB inbox rule schema. Rules omitted")
        return
      end

      # Walk the primary key once. Only fetch private strings for included
      # owners, without constructing a query for every account on the board.
      flag = flag_available?
      excluded = unknown = 0
      cursor = -1
      loop do
        keys = @db.query("SELECT rule_id,user_id FROM {prefix}privmsgs_rules WHERE rule_id>#{cursor} ORDER BY rule_id LIMIT #{PAGE}").rows
        break if keys.empty?
        selected = {}
        keys.each do |id, owner|
          raise Invalid, "Invalid phpBB inbox rule cursor" unless id.is_a?(Integer) && SMALL.cover?(id) && id > cursor
          cursor = id
          if id.zero? || !owner.positive? || !members.include?(owner)
            excluded += 1
          else
            selected[id] = owner
          end
        end
        if selected.any?
          details(selected.keys, flag).each do |id, owner, *values|
            unless selected.delete(id) == owner
              raise Invalid, "phpBB inbox rule ownership changed during capture"
            end
            fields = self.class.validate!((FIELDS + ["user_message_rules"]).zip(values).to_h, @engine)
            unknown += 1 if fields["user_message_rules"].nil?
            yield({ "member" => owner, "origin_id" => id, "fields" => fields })
          end
          raise Invalid, "phpBB inbox rules changed during capture" unless selected.empty?
        end
        break if keys.size < PAGE
      end
      @issue.call("inbox_record", 0, "#{excluded} phpBB inbox rules omitted for excluded owners or invalid IDs") if excluded.positive?
      @issue.call("inbox_record", 0, "#{unknown} phpBB inbox rules have an unknown owner setting") if unknown.positive?
    end

    private

    def details(ids, flag)
      @db.query(<<~SQL).rows
        SELECT r.rule_id,r.user_id,#{FIELDS.map { |field| "r.#{field}" }.join(",")},#{flag ? "u.user_message_rules" : "NULL"}
        FROM {prefix}privmsgs_rules r
        #{"LEFT JOIN {prefix}users u ON u.user_id=r.user_id" if flag}
        WHERE r.rule_id IN (#{ids.join(",")}) ORDER BY r.rule_id
      SQL
    end

    def rule_schema?
      columns = @db.query("SHOW COLUMNS FROM {prefix}privmsgs_rules").rows
      return false unless columns.map(&:first).sort == (FIELDS + %w[rule_id user_id]).sort
      small = /\Amediumint(?:\(\d+\))? unsigned\z/
      user = USER_IDS.fetch(@engine) == SMALL ? small : /\Aint(?:\(\d+\))? unsigned\z/
      columns.all? do |name, type, nullable, index, *|
        format = case name
        when "user_id", "rule_user_id" then user
        when "rule_string" then /\Avarchar\(255\)\z/
        when "rule_folder_id" then /\Aint(?:\(\d+\))?\z/
        else small
        end
        format.match?(type.downcase) && nullable == "NO" && (index == "PRI") == (name == "rule_id")
      end
    end

    def flag_available?
      return false unless @db.table_names.include?("users")
      columns = @db.query("SHOW COLUMNS FROM {prefix}users").rows
      columns.select { |c| c[3] == "PRI" }.map(&:first) == ["user_id"] &&
        columns.any? { |name, type, *| name == "user_message_rules" && /\Atinyint(?:\(\d+\))? unsigned\z/.match?(type.downcase) }
    end
  end
end
