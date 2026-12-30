require "set"

module BoardMove
  # SMF 2.0 stores PHP-serialized criteria/actions; SMF 2.1 stores JSON.
  # Both are opaque evidence. Never parse native predicates, resolve their
  # local IDs or apply their label/deletion actions during a transfer.
  class SmfInboxRules
    ENGINES = %w[smf20 smf21].freeze
    FIELDS = %w[rule_name criteria actions delete_pm is_or].freeze
    RULE_ID_MAX = 2**32 - 1
    MEMBER_ID_MAX = { "smf20" => 2**32 - 1, "smf21" => 2**24 - 1 }.freeze
    TEXT_BYTES = 65_535
    NAME_CHARS = 60
    MEMBER_BATCH = 250
    ROW_BATCH = 24
    private_constant :MEMBER_BATCH, :ROW_BATCH

    def initialize(db, engine, issue:)
      raise Invalid, "Unsupported SMF inbox rule profile" unless ENGINES.include?(engine)
      @db, @engine, @issue = db, engine, issue
    end

    # Validate exactly the stock stored field shape, not the contents of the
    # serialized strings. Unusual unsigned flag values and empty text remain
    # valid archival data; the reader separately reports unusual values.
    def self.validate!(fields, engine)
      unless ENGINES.include?(engine) && fields.is_a?(Hash) && fields.keys.all? { |key| key.is_a?(String) } && fields.keys.sort == FIELDS.sort &&
          utf8?(fields["rule_name"], NAME_CHARS * 4) && fields["rule_name"].length <= NAME_CHARS &&
          %w[criteria actions].all? { |key| utf8?(fields[key], TEXT_BYTES) } &&
          %w[delete_pm is_or].all? { |key| fields[key].is_a?(Integer) && fields[key].between?(0, 255) }
        raise Invalid, "Invalid SMF inbox rule fields"
      end
      fields
    end

    def each(members:)
      return enum_for(__method__, members: members) unless block_given?
      unless members.is_a?(Set) && members.all? { |id| id.is_a?(Integer) && id.between?(1, MEMBER_ID_MAX.fetch(@engine)) }
        raise Invalid, "Invalid SMF inbox rule member selection"
      end
      return if members.empty? || !@db.table_names.include?("pm_rules")
      unless complete_schema?
        notice(0, "Unsupported native inbox rule schema; rules omitted")
        return
      end

      # The secondary owner index and primary rule key provide a stable
      # ordered cursor without scanning unrelated owners' private text.
      members.to_a.sort.each_slice(MEMBER_BATCH) do |page|
        each_page(page.to_set) { |row| yield row }
      end
    end

    def self.utf8?(value, bytes)
      value.is_a?(String) && value.valid_encoding? && (value.encoding == Encoding::UTF_8 || value.ascii_only?) && value.bytesize <= bytes
    end
    private_class_method :utf8?

    private

    def complete_schema?
      columns = @db.query("SHOW FULL COLUMNS FROM {prefix}pm_rules").rows
      owner = @engine == "smf20" ? "int" : "mediumint"
      types = {
        "id_rule" => /\Aint(?:\([0-9]+\))? unsigned\z/,
        "id_member" => /\A#{owner}(?:\([0-9]+\))? unsigned\z/,
        "rule_name" => /\Avarchar\(60\)\z/, "criteria" => /\Atext\z/, "actions" => /\Atext\z/,
        "delete_pm" => /\Atinyint(?:\([0-9]+\))? unsigned\z/, "is_or" => /\Atinyint(?:\([0-9]+\))? unsigned\z/
      }
      columns.map(&:first).sort == types.keys.sort &&
        columns.select { |column| column[4] == "PRI" }.map(&:first) == ["id_rule"] &&
        columns.all? do |name, type, collation, nullable, _, _, extra, *|
          nullable == "NO" && types.fetch(name).match?(type.downcase) &&
            (name == "id_rule" ? extra == "auto_increment" : extra.to_s.empty?) &&
            (!%w[rule_name criteria actions].include?(name) || /\Autf8(?:mb[34])?_/.match?(collation.to_s))
        end
    end

    def each_page(members)
      owners = members.to_a.sort.join(",")
      last = nil
      loop do
        cursor = last ? " AND (id_member>#{last[0]} OR (id_member=#{last[0]} AND id_rule>#{last[1]}))" : ""
        rows = @db.query(<<~SQL).rows
          SELECT id_member,id_rule,#{FIELDS.join(',')},OCTET_LENGTH(rule_name),OCTET_LENGTH(criteria),OCTET_LENGTH(actions)
          FROM {prefix}pm_rules WHERE id_member IN (#{owners})#{cursor}
          ORDER BY id_member,id_rule LIMIT #{ROW_BATCH}
        SQL
        rows.each do |member, id, *values|
          key = [member, id]
          unless members.include?(member) && id.is_a?(Integer) && id.between?(0, RULE_ID_MAX) && (!last || (key <=> last).positive?)
            raise Invalid, "Invalid native inbox rule cursor or owner"
          end
          last = key
          if id.zero?
            notice(0, "Native inbox rule has an invalid identifier; omitted")
            next
          end
          fields = FIELDS.zip(values.take(FIELDS.size)).to_h
          begin
            self.class.validate!(fields, @engine)
            unless values.drop(FIELDS.size) == fields.values_at("rule_name", "criteria", "actions").map(&:bytesize)
              raise Invalid, "Native inbox rule text encoding is not exact"
            end
          rescue Invalid
            notice(id, "Invalid or oversized native inbox rule fields; omitted")
            next
          end
          if fields.values_at("delete_pm", "is_or").any? { |flag| ![0, 1].include?(flag) }
            notice(id, "Native inbox rule has unusual flags; retained privately")
          end
          if fields.values_at("rule_name", "criteria", "actions").any?(&:empty?)
            notice(id, "Native inbox rule has unusual empty fields; retained privately")
          end
          yield({ "member" => member, "origin_id" => id, "fields" => fields })
        end
        break if rows.size < ROW_BATCH
      end
    end

    def notice(id, reason) = @issue.call("inbox_record", id, reason)
  end
end
