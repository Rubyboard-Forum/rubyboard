require "date"
require_relative "calendar_record"

module BoardMove
  # Read-only, bounded native catalog inventory. All references and ACL
  # values are literal native evidence. No HTML/PHP/recurrence parser runs.
  class NativeCalendarSource
    BATCH = 100
    CATALOG = "0" * 32
    private_constant :BATCH, :CATALOG

    def initialize(db, engine, issue:)
      raise Invalid, "Unsupported native calendar profile" unless ENGINES.include?(engine)
      @db, @engine, @issue = db, engine, issue
    end

    def each
      return enum_for(__method__) unless block_given?
      return unless CalendarRecord::ENGINES.include?(@engine)
      @ordinals = Hash.new(0)
      return unless verify_schema!
      if @engine == "mybb18"
        mybb { |row| yield row }
      else
        smf { |row| yield row }
      end
    end

    private

    def mybb
      fields = CalendarRecord::MYBB_CALENDAR
      primary_rows("calendars", "cid", fields) { |id, values| yield record("calendar", id, fields, values) }
      fields = CalendarRecord::MYBB_EVENT
      primary_rows("events", "eid", fields) do |id, values|
        row = record("event", id, fields, values)
        event = row.fetch("fields")
        unless %w[visible private usingtime ignoretimezone].all? { |key| [0, 1].include?(event[key]) }
          report(id, "MyBB event has an unrecognized status flag")
        end
        report(id, "MyBB event ends before it starts") if event["endtime"].positive? && event["endtime"] < event["starttime"]
        yield row
      end
      flags = CalendarRecord::MYBB_FLAGS
      primary_rows("usergroups", "gid", flags) do |id, values|
        yield ordinal("policy", ["gid"] + flags, [id] + values)
      end
      grouped_rows("calendarpermissions", %w[cid gid] + flags) do |values|
        yield ordinal("policy", %w[cid gid] + flags, values)
      end
      primary_rows("settings", "sid", %w[name value], filter: "BINARY name='enablecalendar'") do |id, values|
        yield record("setting", id, %w[name value], values)
      end
    end

    def smf
      fields = CalendarRecord::SMF_HOLIDAY
      primary_rows("calendar_holidays", "id_holiday", fields, cast: %w[event_date]) do |id, values|
        row = record("holiday", id, fields, values)
        report(id, "SMF holiday has a non-calendar date") unless real_date?(row.dig("fields", "event_date"))
        yield row
      end
      fields = CalendarRecord::SMF_EVENT + (@engine == "smf21" ? CalendarRecord::SMF_TIMED : [])
      primary_rows("calendar", "id_event", fields, cast: fields & %w[start_date end_date start_time end_time]) do |id, values|
        row = record("event", id, fields, values)
        event = row.fetch("fields")
        if !real_date?(event["start_date"]) || !real_date?(event["end_date"]) || event["end_date"] < event["start_date"]
          report(id, "SMF event has an invalid or reversed date range")
        end
        if event["id_board"].zero? != event["id_topic"].zero?
          report(id, "SMF event has an incomplete board and topic reference")
        end
        if @engine == "smf21" && [event["start_time"], event["end_time"]].any? &&
            [event["start_time"], event["end_time"], event["timezone"]].any? { |v| v.nil? || v.empty? }
          report(id, "SMF event has incomplete time or timezone evidence")
        end
        yield row
      end
      fields = CalendarRecord::SMF_POLICY
      filter = "BINARY permission IN (#{CalendarRecord::SMF_PERMISSIONS.map { |value| quote(value) }.join(',')})"
      grouped_rows("permissions", fields, filter: filter) { |values| yield ordinal("policy", fields, values) }
      names = CalendarRecord::SMF_SETTINGS.map { |value| quote(value) }.join(",")
      @db.query("SELECT variable, value FROM {prefix}settings WHERE BINARY variable IN (#{names}) ORDER BY BINARY variable").rows.each do |values|
        yield ordinal("setting", %w[variable value], values)
      end
    end

    # Accept a completely absent calendar in a slim template, but never
    # mistake a partially installed catalog or missing rights metadata for an
    # empty one. Additional unknown columns on core tables need review.
    def verify_schema!
      if @engine == "mybb18"
        core = { "calendars" => ["cid"] + CalendarRecord::MYBB_CALENDAR,
          "events" => ["eid"] + CalendarRecord::MYBB_EVENT,
          "calendarpermissions" => %w[cid gid] + CalendarRecord::MYBB_FLAGS }
        supporting = { "usergroups" => ["gid"] + CalendarRecord::MYBB_FLAGS, "settings" => %w[sid name value] }
        keys = { "calendars" => "cid", "events" => "eid", "usergroups" => "gid", "settings" => "sid" }
      else
        core = { "calendar_holidays" => ["id_holiday"] + CalendarRecord::SMF_HOLIDAY,
          "calendar" => ["id_event"] + CalendarRecord::SMF_EVENT + (@engine == "smf21" ? CalendarRecord::SMF_TIMED : []) }
        supporting = { "permissions" => CalendarRecord::SMF_POLICY, "settings" => %w[variable value] }
        keys = { "calendar_holidays" => "id_holiday", "calendar" => "id_event" }
      end
      available = @db.table_names
      if (available & core.keys).empty?
        report(0, "Native calendar tables are absent")
        return false
      end
      (core.merge(supporting)).each do |table, fields|
        raise Invalid, "Incomplete native calendar tables" unless available.include?(table)
        columns = @db.query("SHOW COLUMNS FROM {prefix}#{table}").rows
        names = columns.map(&:first)
        valid = core.key?(table) ? names.sort == fields.sort : (fields - names).empty?
        valid &&= columns.select { |column| column[3] == "PRI" }.map(&:first) == [keys.fetch(table)] if keys.key?(table)
        raise Invalid, "Unexpected native calendar schema" unless valid
      end
      true
    end

    def primary_rows(table, key, fields, cast: [], filter: nil)
      filter = filter ? " AND (#{filter})" : ""
      invalid = @db.query("SELECT 1 FROM {prefix}#{table} WHERE (#{key} IS NULL OR #{key}<=0)#{filter} LIMIT 1").rows.any?
      raise Invalid, "Invalid native calendar identifier" if invalid
      selected = [key] + fields.map { |field| cast.include?(field) ? "CAST(#{field} AS CHAR)" : field }
      last = 0
      loop do
        rows = @db.query("SELECT #{selected.join(',')} FROM {prefix}#{table} WHERE #{key}>#{last}#{filter} ORDER BY #{key} LIMIT #{BATCH}").rows
        rows.each do |id, *values|
          raise Invalid, "Invalid native calendar cursor" unless id.is_a?(Integer) && id > last
          last = id
          yield id, values
        end
        break if rows.size < BATCH
      end
    end

    # MyBB stores duplicate calendar-permission rows without a primary key.
    # Group exact tuples only to page deterministically, then emit the actual
    # multiplicity. Values are validated before they become cursor literals.
    def grouped_rows(table, fields, filter: nil)
      tuple = fields.join(",")
      after = nil
      loop do
        conditions = [filter, after].compact
        where = conditions.empty? ? "" : " WHERE #{conditions.join(' AND ')}"
        rows = @db.query("SELECT #{tuple}, COUNT(*) FROM {prefix}#{table}#{where} GROUP BY #{tuple} ORDER BY #{tuple} LIMIT #{BATCH}").rows
        rows.each do |*values, count|
          raise Invalid, "Invalid calendar policy multiplicity" unless count.is_a?(Integer) && count.positive?
          count.times { yield values }
          after = "(#{tuple})>(#{values.map { |value| quote(value) }.join(',')})"
        end
        break if rows.size < BATCH
      end
    end

    def quote(value)
      return value.to_s if value.is_a?(Integer)
      unless (CalendarRecord::SMF_PERMISSIONS + CalendarRecord::SMF_SETTINGS).include?(value)
        raise Invalid, "Invalid calendar query value"
      end
      "'#{value}'"
    end

    def ordinal(kind, fields, values)
      @ordinals[kind] += 1
      record(kind, @ordinals[kind], fields, values)
    end

    def record(kind, id, fields, values)
      CalendarRecord.validate!({ "type" => "calendar_record", "catalog" => CATALOG, "engine" => @engine,
        "kind" => kind, "id" => id, "fields" => fields.zip(values).to_h })
    end

    def real_date?(text)
      year, month, day = text.split("-").map(&:to_i)
      year.positive? && Date.valid_date?(year, month, day, Date::GREGORIAN)
    end

    def report(id, reason) = @issue.call("calendar_record", id, reason)
  end
end
