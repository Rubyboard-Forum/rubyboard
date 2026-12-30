# Four synthetic accounts exercise native and RubyBoard-only choices.
module AccountFieldsFixture
  RECORDS = {
    "Author" => {
      "engine" => "mybb18",
      "values" => { "showimages" => 0, "showsigs" => 0, "showavatars" => 1, "showvideos" => 0,
        "birthday" => "1-12-", "birthdayprivacy" => "none", "awayreason" => "Vacaciones & 雪", "away" => 1,
        "warningpoints" => 5, "reputation" => -7, "coppauser" => 0 },
      "context" => { "enablewarningsystem" => 1, "maxwarningpoints" => 10, "coppa" => "enabled" }
    },
    "Host" => {
      "engine" => "phpbb33", "values" => { "user_options" => 2**30 + 9, "user_new" => 1, "user_warnings" => 0,
        "user_colour" => "a0b1c2", "user_jabber" => "archived@example.test" },
      "context" => { "new_member_post_limit" => 5, "warnings_expire_days" => 60 }
    },
    "Peer" => {
      "engine" => "smf21", "values" => { "warning" => 60, "pm_prefs" => 2, "mod_prefs" => "m",
        "smiley_set" => "classic", "alerts" => 0 },
      "context" => { "warning_watch" => 10, "warning_moderate" => 40, "warning_mute" => 60 },
      "reading" => { "show_images" => false }
    },
    "Reader" => {
      "engine" => "rubyboard", "values" => {}, "context" => {},
      "reading" => { "show_avatars" => false, "show_videos" => false }
    }
  }.freeze

  def self.check(rows)
    actual = rows.filter_map { |row| [row.fetch("name"), row["account_fields"]] if row.key?("account_fields") }
    raise "Private account fields changed" unless actual.length == RECORDS.size && actual.to_h == RECORDS
  end
end
