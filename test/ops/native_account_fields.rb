#!/usr/bin/env ruby
# Private account settings rehearsal on freshly populated private databases. Use only a synthetic socket-only lab.
# DISPOSABLE_TEST=yes TEMPLATE_DB=rb_templates TEMPLATE_PREFIX=qa476 ruby test/ops/native_account_fields.rb
# APPDIR may point to a separate private copy of the proposed release.
require "json"
require "pathname"
require "set"
require "securerandom"
require "trilogy"
app = Pathname.new(ENV.fetch("APPDIR", File.expand_path("../..", __dir__))).realpath
%w[board_transfer board_transfer/database board_move board_move/native_accounts board_move/native_account_fields].each do |library|
  require app.join("lib", library).to_s
end
profiles = { "phpbb30" => "p30", "phpbb31" => "p31", "phpbb32" => "p32", "phpbb33" => "phpbb",
  "smf20" => "s20", "smf21" => "smf", "mybb18" => "mybb" }
abort "Choose supported profiles only" unless (ARGV - profiles.keys).empty?
profiles = profiles.slice(*ARGV) if ARGV.any?
template, base = ENV.values_at("TEMPLATE_DB", "TEMPLATE_PREFIX")
abort "Use synthetic profile schema templates" unless ENV["DISPOSABLE_TEST"] == "yes" &&
  File.socket?(ENV.fetch("DB_SOCKET")) && template&.match?(/\Arb_[a-z0-9_]{1,48}\z/) && base&.match?(/\Aqa[0-9]+\z/)
connection = Trilogy.new(socket: ENV.fetch("DB_SOCKET"), username: ENV.fetch("DB_USER"),
  password: (File.read(ENV["DB_PASSWORD_FILE"]).chomp if ENV["DB_PASSWORD_FILE"]), encoding: "utf8mb4")
abort "Use a private socket-only lab" unless connection.query("SELECT @@skip_networking").rows == [[1]]
$stdout.sync = true


def check(ok, error)
  raise error unless ok
end

def refused
  yield
  raise "Expected account check to refuse the operation"
rescue BoardMove::Invalid
  true
end

# Explicit examples independent of the adapter's own column and bit lists.
# SMF 2.0 has no alerts column. A zero value and a missing field are distinct.
def fixture(db, engine)
  if engine.start_with?("phpbb")
    context = { "new_member_post_limit" => 4, "warnings_expire_days" => 91 }
    context.each { |key, value| db.insert("config", config_name: key, config_value: value.to_s) }
    values = {
      "user_warnings" => 3, "user_last_warning" => 1_700_000_001, "user_new" => 1,
      "user_topic_show_days" => 14, "user_topic_sortby_type" => "s", "user_topic_sortby_dir" => "a",
      "user_post_show_days" => 30, "user_post_sortby_type" => "t", "user_post_sortby_dir" => "d",
      "user_options" => 0x8001_0011, "user_style" => 5, "user_colour" => "14D7C2",
      "user_birthday" => " 4- 9-1988", "user_jabber" => "PrivateMarker@example.invalid",
      "user_last_search" => 1_700_000_002, "user_last_privmsg" => 1_700_000_003,
      "user_reminded" => 2, "user_reminded_time" => 1_700_000_004
    }
  elsif engine.start_with?("smf")
    thresholds = { "warning_watch" => 17, "warning_moderate" => 42, "warning_mute" => 83, "postmod_active" => 0 }
    context = thresholds.merge("warning_enable" => 1, "warning_decrement" => 3)
    thresholds.merge("warning_settings" => "1,8,3").each do |key, value|
      db.insert("settings", variable: key, value: value.to_s)
    end
    values = {
      "warning" => 48, "pm_prefs" => 7, "mod_prefs" => "PrivateMarker",
      "id_theme" => 2, "smiley_set" => "árbol", "total_time_logged_in" => 2_500_000_000,
      "new_pm" => 1, "id_msg_last_visit" => 314
    }
    values["alerts"] = 9 if engine == "smf21"
  else
    context = { "enablewarningsystem" => 1, "maxwarningpoints" => 19, "coppa" => "deny" }
    context.each { |key, value| db.insert("settings", name: key, value: value.to_s, optionscode: "", description: "") }
    values = {
      "warningpoints" => 8, "moderateposts" => 1, "moderationtime" => 1_700_000_001,
      "suspendposting" => 0, "suspensiontime" => 0, "coppauser" => 1,
      "suspendsignature" => 1, "suspendsigtime" => 1_700_000_002, "threadmode" => "threaded",
      "showimages" => 1, "showvideos" => 0, "showsigs" => 0, "showavatars" => 1, "showquickreply" => 0,
      "showredirect" => 1, "ppp" => 20, "tpp" => 25, "daysprune" => 60, "showcodebuttons" => 0,
      "classicpostbit" => 1, "sourceeditor" => 1, "style" => 4, "birthday" => "7-2-1986",
      "birthdayprivacy" => "age", "buddyrequestsauto" => 1, "away" => 1, "awaydate" => 1_700_000_003,
      "returndate" => "9-6-2028", "awayreason" => "PrivateMarker & Más", "referrer" => 63,
      "referrals" => 2, "reputation" => -31, "timeonline" => 2_700_000_000, "lastpost" => 1_700_000_004
    }
  end

  { "engine" => engine, "context" => context, "values" => values }
end

def snapshot(db, table, key)
  result = db.query("SELECT * FROM {prefix}#{table} ORDER BY #{key}")
  result.rows.to_h do |values|
    row = result.fields.zip(values).to_h
    [row.fetch(key), row]
  end
end

# Preserve all unrelated bits (e.g. phpBB viewflash, attachsig and high bits).
def changed(row, engine, choices)
  result = row.dup
  if engine.start_with?("phpbb")
    { "show_images" => 1, "show_signatures" => 8, "show_avatars" => 16 }.each do |field, bit|
      next unless choices.key?(field)
      result["user_options"] = choices[field] ? result["user_options"] | bit : result["user_options"] & ~bit
    end
  elsif engine == "mybb18"
    { "show_images" => "showimages", "show_videos" => "showvideos", "show_signatures" => "showsigs",
      "show_avatars" => "showavatars" }.each do |field, column|
      result[column] = choices[field] ? 1 : 0 if choices.key?(field)
    end
  end
  result
end

schema = "rb_account_fields_#{SecureRandom.hex(8)}"
connection.query("CREATE DATABASE #{schema} CHARACTER SET utf8mb4")
begin
  connection.query("USE #{schema}")
  profiles.each do |engine, suffix|
    db = BoardTransfer::Database.new(connection, "fields_#{suffix}_")
    table, pk, config, email, state, active = case engine
    when "mybb18" then ["users", "uid", "settings", "email", "usergroup", 2]
    when "smf20", "smf21" then ["members", "id_member", "settings", "email_address", "is_activated", 1]
    else ["users", "user_id", "config", "user_email", "user_type", 0]
    end
    # The templates supply DDL only. Never copy or change an existing user.
    [table, config].each do |name|
      db.query("CREATE TABLE {prefix}#{name} LIKE #{template}.#{base}#{suffix}_#{name}")
      db.query("ALTER TABLE {prefix}#{name} ENGINE=InnoDB")
    end
    db.query("ALTER TABLE {prefix}#{table} AUTO_INCREMENT=10")
    warnings = []
    issue = lambda do |kind, id, reason|
      check(kind == "account_fields" && id.is_a?(Integer) && !/PrivateMarker|example\.invalid|1988|1986|árbol|Más/i.match?(reason),
        "Unexpected or identifying account warning")
      warnings << id
    end
    db.snapshot(write: true) do
      accounts = BoardMove::NativeAccounts.new(db, engine, SecureRandom.hex(32))
      source, target, unrelated = (1..3).map do |id|
        accounts.add("id" => id, "name" => "CheckOwner#{id}", "time" => 1_700_000_000, "status" => "restricted")
      end
      expected = fixture(db, engine)
      values = expected.fetch("values")
      db.update(table, pk, source, values)
      db.update(table, pk, target, user_options: 0xc800_004e) if engine.start_with?("phpbb")
      adapter = BoardMove::NativeAccountFields.new(db, engine, issue: issue)
      check(adapter.read([]) == {}, "Empty owner selection returned account data")
      ids = Set.new([target, *(2000..2250), source])
      records = adapter.read(ids)
      check(records.keys.sort == [source, target].sort, "Owner scope or pagination mismatch")
      record = records.fetch(source)
      check(record.eql?(expected), "Exact source values, field types or context changed")
      check(BoardMove::AccountFields.parse(JSON.generate(record)).eql?(expected), "Account JSON did not round-trip")
      check(!adapter.unverified?(source) && warnings.empty?, "Unexpected stock read warning")
      choices = { "show_images" => true, "show_signatures" => false, "show_avatars" => true }
      choices["show_videos"] = false if engine == "mybb18"
      choices = {} if engine.start_with?("smf")
      check(BoardMove::AccountFields.reading(record) == choices, "Wrong native media bit or invented preference")

      before = snapshot(db, table, pk)
      adapter.apply(target, record)
      check(snapshot(db, table, pk) == before.merge(target => changed(before[target], engine, choices)),
        "Native settings changed outside the supported media preferences")
      check(warnings.empty?, "Supported native choices incorrectly warned")
      # Test every possible combination, including overrides on top of raw
      # fields and unsupported choices. No SMF account field is user-facing.
      16.times do |mask|
        overrides = %w[show_images show_videos show_signatures show_avatars].each_with_index.to_h do |key, bit|
          [key, mask[bit] == 1]
        end
        prior = snapshot(db, table, pk)
        warnings.clear
        adapter.apply(target, record.merge("reading" => overrides))
        check(snapshot(db, table, pk) == prior.merge(target => changed(prior[target], engine, overrides)),
          "Wrong display update or unrelated account data changed")
        unsupported = overrides.any? { |key, value| !value && !choices.key?(key) }
        check(warnings == (unsupported ? [target] : []), "Unsupported hidden media warning mismatch")
      end
      partial = { "engine" => "rubyboard", "context" => {}, "values" => {}, "reading" => { "show_images" => false } }
      prior = snapshot(db, table, pk)
      adapter.apply(target, partial)
      check(snapshot(db, table, pk) == prior.merge(target => changed(prior[target], engine, partial["reading"])),
        "Partial overrides reset unrelated choices")
      refused { adapter.apply(target, partial.merge("reading" => { "show_images" => 0 })) }
      refused { adapter.apply(target, record.merge("values" => values.merge("unknown" => 1))) }

      if table == "users"
        db.update(table, pk, unrelated, state => active)
        db.update(table, pk, target, email => "PrivateMarker@example.invalid")
        locked = snapshot(db, table, pk)
        [unrelated, target, 99_999].each { |id| refused { adapter.apply(id, partial) } }
        check(snapshot(db, table, pk) == locked, "Enabled, missing or reassigned account was modified")
      end

      unsafe = %w[user_jabber mod_prefs awayreason].find { |key| values.key?(key) }
      db.update(table, pk, source, unsafe => "PrivateMarker\0")
      warnings.clear
      result = adapter.read([source]).fetch(source)
      check(adapter.unverified?(source) && warnings == [source] && result == expected.merge("values" => values.except(unsafe)),
        "Malformed private field must be omitted with a generic review warning")
      puts "#{engine}: #{values.size} typed fields and #{expected['context'].size} policy fields, owner scope, all 16 display combinations and malformed input passed"
    end
    check(snapshot(db, table, pk).empty?, "Disposable account rollback failed")
  end
ensure
  connection.query("DROP DATABASE #{schema}")
  connection.close
end
