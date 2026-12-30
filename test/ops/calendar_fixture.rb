module CalendarFixture
  def self.rows
    [
      row("smf20", "a", "holiday", 15, "event_date" => "0004-02-29", "title" => "Leap day"),
      row("smf20", "a", "event", 16, "start_date" => "2027-10-30", "end_date" => "2027-10-31",
        "id_board" => 3, "id_topic" => 9, "title" => "Private branch <b>event</b>", "id_member" => 5),
      row("smf20", "a", "policy", 1, "id_group" => -1, "permission" => "calendar_view", "add_deny" => 0),
      row("smf21", "b", "holiday", 15, "event_date" => "1004-02-29", "title" => "Leap day"),
      row("smf21", "b", "event", 16, "start_date" => "2027-10-31", "end_date" => "2027-11-01",
        "id_board" => 0, "id_topic" => 0, "title" => "Clock change", "id_member" => 8,
        "start_time" => "02:30:00", "end_time" => "03:00:00", "timezone" => "Europe/Madrid", "location" => "Club room"),
      row("smf21", "b", "setting", 1, "variable" => "cal_enabled", "value" => "0"),
      row("mybb18", "c", "calendar", 2, "name" => "Meetings", "disporder" => 3, "startofweek" => 1,
        "showbirthdays" => 0, "eventlimit" => 5, "moderation" => 1, "allowhtml" => 0, "allowmycode" => 1,
        "allowimgcode" => 0, "allowvideocode" => 0, "allowsmilies" => 0),
      row("mybb18", "c", "event", 3, "cid" => 2, "uid" => 7, "name" => "Confidential appointment",
        "description" => "Synthetic private notes & café", "visible" => 0, "private" => 1, "dateline" => 1_798_000_000,
        "starttime" => 1_798_100_000, "endtime" => 0, "timezone" => "5.5", "ignoretimezone" => 0,
        "usingtime" => 1, "repeats" => ""),
      row("mybb18", "c", "policy", 1, "gid" => 1, "canviewcalendar" => 0, "canaddevents" => 0,
        "canbypasseventmod" => 0, "canmoderateevents" => 0),
      row("mybb18", "c", "policy", 2, "cid" => 2, "gid" => 4, "canviewcalendar" => 1, "canaddevents" => 1,
        "canbypasseventmod" => 1, "canmoderateevents" => 1)
    ]
  end

  def self.check!(actual)
    order = ->(record) { record.values_at("catalog", "kind", "id") }
    sorted = actual.sort_by(&order)
    raise "Calendar archive changed across transfer" unless sorted == rows.sort_by(&order)
    sorted
  end

  def self.row(engine, catalog, kind, id, fields)
    { "type" => "calendar_record", "catalog" => catalog * 32, "engine" => engine, "kind" => kind, "id" => id, "fields" => fields }
  end
  private_class_method :row
end
