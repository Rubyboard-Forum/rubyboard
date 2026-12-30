module BoardMove
  # Calendar rows are a restricted archive. Never interpret permission values,
  # dates, PHP recurrence text or markup as instructions for the new board.
  module CalendarRecord
    ENGINES = %w[mybb18 smf20 smf21].freeze
    KEYS = %w[catalog engine fields id kind type].freeze
    SMF_HOLIDAY = %w[event_date title].freeze
    SMF_EVENT = %w[start_date end_date id_board id_topic title id_member].freeze
    SMF_TIMED = %w[start_time end_time timezone location].freeze
    SMF_POLICY = %w[id_group permission add_deny].freeze
    SMF_PERMISSIONS = %w[calendar_view calendar_post calendar_edit calendar_edit_own calendar_edit_any].freeze
    SMF_SETTINGS = %w[cal_enabled cal_minyear cal_maxyear cal_daysaslink cal_defaultboard cal_showholidays
      cal_showbdays cal_showevents cal_showweeknum cal_maxspan cal_days_for_index cal_allow_unlinked
      cal_showInTopic cal_disable_prev_next cal_display_type cal_week_links cal_prev_next_links
      cal_short_days cal_short_months cal_export].freeze
    MYBB_CALENDAR = %w[name disporder startofweek showbirthdays eventlimit moderation allowhtml allowmycode
      allowimgcode allowvideocode allowsmilies].freeze
    MYBB_EVENT = %w[cid uid name description visible private dateline starttime endtime timezone ignoretimezone usingtime repeats].freeze
    MYBB_FLAGS = %w[canviewcalendar canaddevents canbypasseventmod canmoderateevents].freeze
    MAX_ID = (2**63 - 1)
    U16 = 0..65_535
    U24 = 0..16_777_215
    U32 = 0..4_294_967_295
    TINY = -128..127
    MAX_TEXT = 65_535

    def self.validate!(row)
      unless row.is_a?(Hash) && row.keys.all?(String) && row.keys.sort == KEYS && row["type"] == "calendar_record" &&
          ENGINES.include?(row["engine"]) && text?(row["catalog"], 32) && /\A[0-9a-f]{32}\z/.match?(row["catalog"]) &&
          integer?(row["id"], 1..MAX_ID) && row["fields"].is_a?(Hash) && row["fields"].keys.all?(String)
        raise Invalid, "Invalid source calendar record"
      end
      valid = row["engine"] == "mybb18" ? mybb?(row) : smf?(row)
      raise Invalid, "Invalid source calendar fields" unless valid
      row
    end

    def self.smf?(row)
      kind, id, fields = row.values_at("kind", "id", "fields")
      case kind
      when "holiday"
        integer?(id, 1..U16.end) && keys?(fields, SMF_HOLIDAY) && date?(fields["event_date"]) && chars?(fields["title"], 255)
      when "event"
        timed = row["engine"] == "smf21"
        integer?(id, 1..U16.end) && keys?(fields, SMF_EVENT + (timed ? SMF_TIMED : [])) &&
          %w[start_date end_date].all? { |key| date?(fields[key]) } && chars?(fields["title"], 255) &&
          integer?(fields["id_board"], U16) && %w[id_topic id_member].all? { |key| integer?(fields[key], U24) } &&
          (!timed || (%w[start_time end_time].all? { |key| fields[key].nil? || time?(fields[key]) } &&
            (fields["timezone"].nil? || chars?(fields["timezone"], 80)) && chars?(fields["location"], 255)))
      when "policy"
        keys?(fields, SMF_POLICY) && integer?(fields["id_group"], -32_768..32_767) &&
          SMF_PERMISSIONS.include?(fields["permission"]) && integer?(fields["add_deny"], TINY)
      when "setting"
        keys?(fields, %w[variable value]) && SMF_SETTINGS.include?(fields["variable"]) && text?(fields["value"], MAX_TEXT)
      else false
      end
    end

    def self.mybb?(row)
      kind, id, fields = row.values_at("kind", "id", "fields")
      case kind
      when "calendar"
        integer?(id, 1..U32.end) && keys?(fields, MYBB_CALENDAR) && chars?(fields["name"], 100) &&
          %w[disporder eventlimit].all? { |key| integer?(fields[key], U16) } &&
          (MYBB_CALENDAR - %w[name disporder eventlimit]).all? { |key| integer?(fields[key], TINY) }
      when "event"
        integer?(id, 1..U32.end) && keys?(fields, MYBB_EVENT) && chars?(fields["name"], 120) &&
          chars?(fields["timezone"], 5) && %w[description repeats].all? { |key| text?(fields[key], MAX_TEXT) } &&
          %w[cid uid dateline starttime endtime].all? { |key| integer?(fields[key], U32) } &&
          %w[visible private ignoretimezone usingtime].all? { |key| integer?(fields[key], TINY) }
      when "policy"
        local = fields.key?("cid")
        keys?(fields, MYBB_FLAGS + (local ? %w[gid cid] : ["gid"])) &&
          integer?(fields["gid"], local ? U32 : 1..U16.end) && (!local || integer?(fields["cid"], U32)) &&
          MYBB_FLAGS.all? { |key| integer?(fields[key], TINY) }
      when "setting"
        integer?(id, 1..U16.end) && keys?(fields, %w[name value]) && fields["name"] == "enablecalendar" && text?(fields["value"], MAX_TEXT)
      else false
      end
    end

    def self.integer?(value, range) = value.is_a?(Integer) && range.cover?(value)
    def self.keys?(fields, expected) = fields.keys.sort == expected.sort
    def self.text?(value, bytes)
      value.is_a?(String) && value.bytesize <= bytes && value.valid_encoding? &&
        (value.encoding == Encoding::UTF_8 || value.ascii_only?)
    end
    def self.chars?(value, length) = text?(value, length * 4) && value.length <= length
    # DATE may contain an old SQL zero date or a historical recurrence
    # sentinel. TIME may contain a negative or greater-than-24-hour value.
    # Validate its stored lexical shape, preserving ambiguous values as data.
    def self.date?(value) = text?(value, 10) && /\A[0-9]{4}-[0-9]{2}-[0-9]{2}\z/.match?(value)
    def self.time?(value)
      text?(value, 10) && /\A-?[0-9]{2,3}:[0-5][0-9]:[0-5][0-9]\z/.match?(value) && value.split(":").first.to_i.abs <= 838
    end
    private_class_method :smf?, :mybb?, :integer?, :keys?, :text?, :chars?, :date?, :time?
  end
end
