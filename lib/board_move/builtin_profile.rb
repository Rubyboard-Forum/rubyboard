require "digest"
require "json"
require "set"

module BoardMove
  # The stock column names below have fixed native meanings. Keep their
  # original strings as private evidence; a profile link, label or text may
  # have different permissions or rendering rules on a later installation.
  class BuiltinProfile
    PREFIX = "builtin:".freeze
    SMF = {
      "personal_text" => "Personal text", "website_title" => "Website title", "website_url" => "Website"
    }.freeze
    FIELDS = {
      "smf20" => SMF.merge("location" => "Location").freeze,
      "smf21" => SMF,
      "mybb18" => { "website" => "Website" }.freeze,
      "phpbb30" => { "user_from" => "Location", "user_website" => "Website",
        "user_occ" => "Occupation", "user_interests" => "Interests" }.freeze
    }.freeze
    # Verified stock upgrade destinations, including their existing dynamic
    # storage. A later choice in these fields supersedes an old fallback.
    ALIASES = {
      "smf" => { "location" => "cust_loca" }.freeze,
      "phpbb" => { "user_from" => "phpbb_location", "user_website" => "phpbb_website",
        "user_occ" => "phpbb_occupation", "user_interests" => "phpbb_interests" }.freeze
    }.freeze
    TEXT = %w[char varchar tinytext text mediumtext longtext].freeze
    BATCH = 250

    def self.builtin?(key) = key.is_a?(String) && key.start_with?(PREFIX)
    def self.column(key) = key.delete_prefix(PREFIX)

    def self.fingerprint(engine, column, label)
      Digest::SHA256.hexdigest(JSON.generate(["stock-profile/1", engine, column, label]))
    end

    def self.valid_record?(row)
      engine, key, label, personal, digest = row.values_at("engine", "field", "label", "personal", "fingerprint")
      return false unless builtin?(key) && personal == false && (!row.key?("type") || row["type"] == "profile_archive")
      expected = FIELDS.dig(engine, column(key))
      expected && label == expected && digest == fingerprint(engine, column(key), label)
    end

    def initialize(db, engine)
      @db, @engine = db, engine
      @table, @owner = if engine.start_with?("smf")
        %w[members id_member]
      elsif engine == "mybb18"
        %w[users uid]
      else
        %w[users user_id]
      end
    end

    def read(members:, issue:)
      return enum_for(__method__, members: members, issue: issue) unless block_given?
      configured = FIELDS.fetch(@engine, {})
      return if configured.empty? || members.empty?
      present = configured.keys & columns.keys
      return if present.empty?
      available = present.select { |name| TEXT.include?(columns.fetch(name).first) }
      if !owner_verified? || available != present
        issue.call("profile", 0, "Stock profile storage is incomplete or unsupported; some values omitted")
        return unless owner_verified?
      end
      return if available.empty?

      members.each_slice(BATCH) do |page|
        ids = page.map { |member| Integer(member) }.join(",")
        @db.query("SELECT #{@owner},#{available.join(',')} FROM {prefix}#{@table} WHERE #{@owner} IN (#{ids}) ORDER BY #{@owner}").rows.each do |member, *values|
          available.zip(values).each do |column, value|
            next if value.nil? || value == ""
            unless ProfileRecord.valid_text?(value) && value.bytesize <= 256 * 1024
              issue.call("profile", member, "Invalid or oversized stock profile value omitted")
              next
            end
            label = configured.fetch(column)
            yield({ "engine" => @engine, "field" => PREFIX + column, "label" => label, "member" => member,
              "value" => value, "personal" => false, "fingerprint" => self.class.fingerprint(@engine, column, label) })
          end
        end
      end
    end

    def alias_key(fields)
      ALIASES.dig(@engine.delete("0-9"), self.class.column(fields.fetch("field")))
    end

    # For same-family returns detect even a change from absent to present
    # storage. An operational schema may retain obsolete stock columns after
    # an upgrade, so inspect their real state without restoring any of them.
    def baseline(fields)
      return NativeProfileRecovery::UNVERIFIED unless owner_verified?
      name = self.class.column(fields.fetch("field"))
      return nil unless columns.key?(name)
      spec = columns.fetch(name)
      return NativeProfileRecovery::UNVERIFIED unless TEXT.include?(spec.first)
      Digest::SHA256.hexdigest(JSON.generate([@table, @owner, name, spec]))
    end

    def occupied(fields)
      return Set.new if fields.empty?
      unless owner_verified?
        return fields.map { |row| [row.fetch("member"), row.fetch("field")] }.to_set
      end
      occupied = Set.new
      fields.group_by { |row| row.fetch("field") }.each do |field, entries|
        column = self.class.column(field)
        next unless columns.key?(column)
        ids = entries.map { |row| row.fetch("member") }.uniq
        if !TEXT.include?(columns.fetch(column).first)
          ids.each { |id| occupied.add([id, field]) }
          next
        end
        ids.each_slice(BATCH) do |page|
          @db.query(<<~SQL).rows.each { |(member)| occupied.add([member, field]) }
            SELECT #{@owner} FROM {prefix}#{@table}
            WHERE #{@owner} IN (#{page.map { |id| Integer(id) }.join(',')}) AND OCTET_LENGTH(`#{column}`)>0
          SQL
        end
      end
      occupied
    end

    private

    def columns
      @columns ||= @db.query(<<~SQL).rows.to_h do |name, *spec|
        SELECT column_name,data_type,column_type,character_maximum_length,character_set_name,collation_name,is_nullable,column_default,column_key
        FROM information_schema.columns WHERE table_schema=DATABASE() AND table_name='{prefix}#{@table}'
      SQL
        [name, spec]
      end
    end

    def owner_verified?
      columns.select { |_, spec| spec.last == "PRI" }.keys == [@owner] &&
        %w[tinyint smallint mediumint int bigint].include?(columns.fetch(@owner).first)
    end
  end
end
