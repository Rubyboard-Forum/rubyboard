module BoardMove
  # The source may withhold results even from a member who can see the topic.
  # Keep the original poll, ordered choices and voter log strictly offline.
  # A separate origin per poll also disambiguates a zero-based choice index.
  class HiddenSmfPoll
    HEADER = "hidden_poll"
    CHOICE = "hidden_poll_choice"
    BALLOT = "hidden_poll_ballot"
    TABLES = { HEADER => "polls", CHOICE => "poll_choices", BALLOT => "log_polls" }.freeze
    KINDS = TABLES.keys.freeze
    REQUIRED = %w[id_poll id_topic question hide_results].freeze
    OPTIONAL = %w[voting_locked max_votes expire_time change_vote guest_vote num_guest_voters reset_poll id_member poster_name].freeze

    def self.validate!(row)
      data = row.fetch("data")
      fields = data.keys
      unless %w[smf20 smf21].include?(row["engine"]) && row["table"] == TABLES.fetch(row["kind"]) &&
          !row.key?("expires") && row["original"].empty? && row.slice(*HistoryRecord::LINKS).empty? &&
          HistoryRecord.id?(data["id_poll"]) && data.all? { |key, value| valid_value?(key, value) }
        raise Invalid, "Invalid confidential poll"
      end
      valid = case row["kind"]
      when HEADER
        (REQUIRED - fields).empty? && (fields - REQUIRED - OPTIONAL).empty? &&
          row["id"] == data["id_poll"] && data["id_topic"].positive? && data["hide_results"].positive?
      when CHOICE
        fields.sort == %w[id_choice id_poll label votes] && row["id"] == data["id_choice"] + 1
      when BALLOT
        fields.sort == %w[id_choice id_member id_poll]
      end
      raise Invalid, "Unexpected confidential poll fields" unless valid
      row
    end

    def self.valid_value?(key, value)
      if %w[question poster_name label].include?(key)
        value.is_a?(String) && value.length <= 255
      else
        HistoryRecord.timestamp?(value)
      end
    end

    def initialize(db, engine, package)
      @db, @engine, @package = db, engine, package
      @package.history_key
      columns = @db.query("SHOW COLUMNS FROM {prefix}polls").rows.map(&:first)
      @fields = %w[id_poll question hide_results] + (OPTIONAL & columns)
      @has_log = @db.table_names.include?("log_polls")
    end

    def capture(topic, poll, time)
      raise Invalid, "Invalid confidential poll identifiers" unless HistoryRecord.id?(topic) && HistoryRecord.id?(poll)
      @origin = SecureRandom.hex(16)
      @time = time
      values = @db.query("SELECT #{@fields.join(',')} FROM {prefix}polls WHERE id_poll=#{poll} LIMIT 2").rows
      raise Invalid, "Missing or ambiguous confidential poll" unless values.one?
      store(HEADER, poll, @fields.zip(values.first).to_h.merge("id_topic" => topic))
      rows("poll_choices", "id_choice,label,votes", poll, "id_choice") do |id, label, count|
        store(CHOICE, id + 1, "id_poll" => poll, "id_choice" => id, "label" => label, "votes" => count)
      end
      unless @has_log
        @package.add("issue", kind: "poll_ballot", id: topic, reason: "Confidential poll voter log unavailable")
        return
      end
      index = 0
      rows("log_polls", "id_member,id_choice", poll, "id_member,id_choice") do |member, choice|
        index += 1
        store(BALLOT, index, "id_poll" => poll, "id_member" => member, "id_choice" => choice)
      end
    end

    private

    def store(kind, id, fields)
      row = { "kind" => kind, "table" => TABLES.fetch(kind), "id" => id, "data" => fields, "time" => @time }
      record = HistoryRecord.build(row, engine: @engine, origin: @origin)
      raise Invalid, "Could not preserve confidential poll" unless @package.add_history(record, preserved: true)
    end

    def rows(table, fields, poll, order)
      offset = 0
      loop do
        page = @db.query("SELECT #{fields} FROM {prefix}#{table} WHERE id_poll=#{poll} ORDER BY #{order} LIMIT 250 OFFSET #{offset}").rows
        page.each { |row| yield(*row) }
        break if page.size < 250
        offset += page.size
      end
    end
  end
end
