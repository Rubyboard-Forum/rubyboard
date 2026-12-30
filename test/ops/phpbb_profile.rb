#!/usr/bin/env ruby
require "trilogy"
require "set"
require_relative "../../lib/board_transfer"
require_relative "../../lib/board_transfer/database"
require_relative "../../lib/board_move"
require_relative "../../lib/board_move/phpbb_profile"

engine = ARGV.fetch(0)
abort "Use a fresh disposable phpBB profile prefix" unless ENV["DISPOSABLE_TEST"] == "yes" && %w[phpbb30 phpbb31 phpbb32 phpbb33].include?(engine)
prefix = ENV.fetch("PREFIX")
abort "Use a nonempty dedicated prefix" unless /\A[a-zA-Z0-9_]{1,40}\z/.match?(prefix)
connection = Trilogy.new(socket: ENV.fetch("DB_SOCKET"), database: ENV.fetch("DB_NAME"), username: ENV.fetch("DB_USER"),
  password: (File.read(ENV["DB_PASSWORD_FILE"]).chomp if ENV["DB_PASSWORD_FILE"]), encoding: "utf8mb4")

def definitions(db, modern, key, label, active: 0, visible: 0, hide: 1, no_view: 1, type: "text", required: 0, order: 0, spanish: false)
  kind = modern ? "profilefields.type.#{type}" : { "int" => 1, "string" => 2, "text" => 3, "dropdown" => 5 }.fetch(type, 99)
  values = { field_ident: key, field_name: key, field_type: kind, field_length: type == "text" ? "5|80" : "40",
    field_minlen: "0", field_maxlen: "1000", field_novalue: "", field_default_value: "", field_validation: ".*",
    field_required: required, field_show_novalue: 0, field_show_on_reg: 0, field_show_on_vt: 0, field_show_profile: visible,
    field_hide: hide, field_no_view: no_view, field_active: active, field_order: order }
  if modern
    values.merge!(field_show_on_pm: 0, field_show_on_ml: 0, field_is_contact: 0, field_contact_desc: "", field_contact_url: "")
  end
  id = db.insert("profile_fields", values)
  db.insert("profile_lang", field_id: id, lang_id: 1, lang_name: label, lang_explain: "Field instructions", lang_default_value: "")
  if spanish
    db.insert("profile_lang", field_id: id, lang_id: 2, lang_name: "Nota histórica", lang_explain: "Instrucciones", lang_default_value: "")
  end
  id
end

def records(adapter, issue)
  adapter.read(members: Set[10, 11], issue: issue).to_a
end

def record(adapter, issue, key, member = 10)
  records(adapter, issue).find { |row| row["field"] == key && row["member"] == member } or raise "Missing #{key}"
end

def profile_row?(db, member)
  db.query("SELECT user_id FROM {prefix}profile_fields_data WHERE user_id=#{member}").rows.any?
end

begin
  db = BoardTransfer::Database.new(connection, prefix)
  raise "Profile test tables already exist" unless (db.table_names & BoardMove::PhpbbProfile::TABLES).empty?
  empty = BoardMove::PhpbbProfile.new(db, engine)
  raise "Absent profile schema yielded values" unless empty.read(members: Set[10], issue: ->(*) {}).to_a.empty?
  missing_issues = []
  raise "Absent profile schema accepted a write" if empty.write({ "field" => "about", "member" => 10 }, member: 20,
    issue: ->(*args) { missing_issues << args })
  raise "Missing schema was not reported" unless missing_issues.one? && missing_issues.first.first == "profile"
  modern = engine != "phpbb30"
  field_type = modern ? "VARCHAR(100) NOT NULL" : "TINYINT NOT NULL"
  extra_fields = if modern
    ", field_show_on_pm TINYINT NOT NULL, field_show_on_ml TINYINT NOT NULL, field_is_contact TINYINT NOT NULL, field_contact_desc VARCHAR(255) NOT NULL, field_contact_url VARCHAR(255) NOT NULL"
  else
    ""
  end
  charset = modern ? "utf8mb4" : "utf8mb3"
  db.query(<<~SQL)
    CREATE TABLE {prefix}users (user_id INT UNSIGNED PRIMARY KEY, user_type TINYINT NOT NULL, user_lang VARCHAR(30) NOT NULL)
    ENGINE=InnoDB DEFAULT CHARSET=#{charset}
  SQL
  db.query(<<~SQL)
    CREATE TABLE {prefix}lang (lang_id INT UNSIGNED PRIMARY KEY, lang_iso VARCHAR(30) NOT NULL, lang_dir VARCHAR(30) NOT NULL)
    ENGINE=InnoDB DEFAULT CHARSET=#{charset}
  SQL
  db.query(<<~SQL)
    CREATE TABLE {prefix}profile_fields (
      field_id INT UNSIGNED AUTO_INCREMENT PRIMARY KEY, field_name VARCHAR(255) NOT NULL, field_type #{field_type},
      field_ident VARCHAR(20) NOT NULL, field_length VARCHAR(20) NOT NULL, field_minlen VARCHAR(255) NOT NULL,
      field_maxlen VARCHAR(255) NOT NULL, field_novalue VARCHAR(255) NOT NULL, field_default_value VARCHAR(255) NOT NULL,
      field_validation VARCHAR(128) NOT NULL, field_required TINYINT NOT NULL, field_show_novalue TINYINT NOT NULL,
      field_show_on_reg TINYINT NOT NULL, field_show_on_vt TINYINT NOT NULL, field_show_profile TINYINT NOT NULL,
      field_hide TINYINT NOT NULL, field_no_view TINYINT NOT NULL, field_active TINYINT NOT NULL,
      field_order INT UNSIGNED NOT NULL#{extra_fields}) ENGINE=InnoDB DEFAULT CHARSET=#{charset}
  SQL
  db.query(<<~SQL)
    CREATE TABLE {prefix}profile_lang (field_id INT UNSIGNED NOT NULL, lang_id INT UNSIGNED NOT NULL,
      lang_name VARCHAR(255) NOT NULL, lang_explain TEXT NOT NULL, lang_default_value VARCHAR(255) NOT NULL,
      PRIMARY KEY (field_id,lang_id)) ENGINE=InnoDB DEFAULT CHARSET=#{charset}
  SQL
  db.query(<<~SQL)
    CREATE TABLE {prefix}profile_fields_lang (field_id INT UNSIGNED NOT NULL, lang_id INT UNSIGNED NOT NULL,
      option_id INT UNSIGNED NOT NULL, field_type #{field_type}, lang_value VARCHAR(255) NOT NULL,
      PRIMARY KEY (field_id,lang_id,option_id)) ENGINE=InnoDB DEFAULT CHARSET=#{charset}
  SQL
  db.query(<<~SQL)
    CREATE TABLE {prefix}profile_fields_data (user_id INT UNSIGNED PRIMARY KEY, pf_about MEDIUMTEXT NOT NULL,
      pf_visible VARCHAR(255) NOT NULL DEFAULT '', pf_staff_note VARCHAR(255) NOT NULL DEFAULT '',
      pf_choice SMALLINT NOT NULL DEFAULT 0, pf_markup VARCHAR(255) NOT NULL DEFAULT '',
      pf_blank_required MEDIUMTEXT NOT NULL, pf_orphan VARCHAR(255) NOT NULL DEFAULT '',
      pf_duplicate VARCHAR(255) NOT NULL DEFAULT '', pf_unknown VARCHAR(255) NOT NULL DEFAULT '',
      `pf_odd-name` VARCHAR(255) NOT NULL DEFAULT '', pf_large MEDIUMTEXT NULL) ENGINE=InnoDB DEFAULT CHARSET=#{charset}
  SQL
  # Database#table_names is a per-connection snapshot. Open a new adapter
  # wrapper after the synthetic fixture DDL, never from adapter#write.
  db = BoardTransfer::Database.new(connection, prefix)
  [[1, "en"], [2, "es"]].each { |id, code| db.insert("lang", lang_id: id, lang_iso: code, lang_dir: code) }
  [[10, 0, "en"], [11, 0, "es"], [12, 0, "en"], [20, 1, "en"], [21, 1, "en"], [22, 0, "en"]].each do |id, type, language|
    db.insert("users", user_id: id, user_type: type, user_lang: language)
  end
  about = definitions(db, modern, "about", "Historical note", spanish: true)
  visible = definitions(db, modern, "visible", "Public note", active: 1, visible: 1, hide: 0, no_view: 0, type: "string")
  definitions(db, modern, "staff_note", "Staff-only field", active: 1, type: "string")
  choice = definitions(db, modern, "choice", "Colour", active: 1, visible: 1, type: "dropdown")
  definitions(db, modern, "markup", "Stored markup", type: "string")
  blank = definitions(db, modern, "blank_required", "Empty public field", active: 1, visible: 1, hide: 0, no_view: 0)
  definitions(db, modern, "duplicate", "Duplicate one", type: "string")
  definitions(db, modern, "Duplicate", "Duplicate two", type: "string")
  definitions(db, modern, "unknown", "Unknown extension", active: 1, visible: 1, type: "extension")
  definitions(db, modern, "large", "Oversized fixture")
  db.insert("profile_fields_lang", field_id: choice, lang_id: 1, option_id: 2,
    field_type: modern ? "profilefields.type.dropdown" : 5, lang_value: "Green")
  db.insert("profile_fields_data", user_id: 10, pf_about: "Café &amp; film", pf_visible: "Member entered text",
    pf_staff_note: "Private moderator value", pf_choice: 2, pf_markup: "&lt;script&gt;", pf_blank_required: "",
    pf_orphan: "Orphan value", pf_duplicate: "Ambiguous value", pf_unknown: "Extension value", pf_large: "x" * (256 * 1024 + 1))
  db.insert("profile_fields_data", user_id: 11, pf_about: "", pf_visible: "Translation missing", pf_blank_required: "")
  db.insert("profile_fields_data", user_id: 12, pf_about: "Excluded member value", pf_blank_required: "")

  adapter = BoardMove::PhpbbProfile.new(db, engine)
  issues = []
  issue = ->(kind, member, reason) { issues << [kind, member, reason] }
  exported = records(adapter, issue)
  raise "Unexpected duplicate, oversized, orphan or excluded value" unless exported.map { |row| [row["member"], row["field"]] }.sort == [
    [10, "about"], [10, "choice"], [10, "markup"], [10, "staff_note"], [10, "unknown"], [10, "visible"], [11, "choice"], [11, "visible"]
  ]
  archived = record(adapter, issue, "about")
  raise "Native raw value or label changed" unless archived.values_at("value", "label", "personal") == ["Café &amp; film", "Historical note", false]
  raise "Ordinary member-visible field lost" unless record(adapter, issue, "visible")["personal"] && record(adapter, issue, "choice")["personal"]
  raise "Raw choice value lost" unless record(adapter, issue, "choice")["value"] == "2"
  raise "Raw zero default or missing translation changed" unless record(adapter, issue, "choice", 11).values_at("value", "personal") == ["0", false]
  raise "Private or unsupported value became personally visible" if record(adapter, issue, "staff_note")["personal"] ||
    record(adapter, issue, "unknown")["personal"] || record(adapter, issue, "visible", 11)["personal"]
  raise "Bad fingerprint" unless /\A[0-9a-f]{64}\z/.match?(archived["fingerprint"])

  # Local database IDs are not semantic definition identifiers.
  new_about = about + 100
  db.update("profile_fields", "field_id", about, field_id: new_about)
  db.update("profile_lang", "field_id", about, field_id: new_about)
  raise "Definition fingerprint depended on local ID" unless record(adapter, issue, "about")["fingerprint"] == archived["fingerprint"]
  db.update("profile_lang", "field_id", new_about, field_id: about)
  db.update("profile_fields", "field_id", new_about, field_id: about)

  db.query("UPDATE {prefix}profile_lang SET lang_name='Changed translation' WHERE field_id=#{about} AND lang_id=2")
  raise "Localized definition was not fingerprinted" if record(adapter, issue, "about")["fingerprint"] == archived["fingerprint"]
  raise "Mismatched localized definition restored" if adapter.write(archived, member: 20, issue: issue)
  db.query("UPDATE {prefix}profile_lang SET lang_name=CONVERT(X'#{'Nota histórica'.unpack1('H*')}' USING utf8mb4) WHERE field_id=#{about} AND lang_id=2")
  raise "Definition fingerprint did not return to original" unless record(adapter, issue, "about")["fingerprint"] == archived["fingerprint"]
  dropdown = record(adapter, issue, "choice")
  db.update("profile_fields_lang", "field_id", choice, lang_value: "Blue")
  raise "Choice semantics were not fingerprinted" if record(adapter, issue, "choice")["fingerprint"] == dropdown["fingerprint"]

  db.update("profile_fields", "field_id", about, field_active: 1)
  raise "Changed visibility allowed restore" if adapter.write(archived, member: 20, issue: issue)
  raise "Active field restored even with its new digest" if adapter.write(record(adapter, issue, "about"), member: 20, issue: issue)
  db.update("profile_fields", "field_id", about, field_active: 0)
  raise "Visible field became writable" if adapter.write(record(adapter, issue, "visible"), member: 20, issue: issue)
  raise "Staff-only active field became writable" if adapter.write(record(adapter, issue, "staff_note"), member: 20, issue: issue)
  raise "Markup could be restored" if adapter.write(record(adapter, issue, "markup"), member: 20, issue: issue)
  raise "Active account could be overwritten" if adapter.write(archived, member: 22, issue: issue)
  raise "Unrepresentable emoji restored to legacy charset" if !modern && adapter.write(archived.merge("value" => "😊"), member: 20, issue: issue)
  raise "Refused restoration created a row" if profile_row?(db, 20) || profile_row?(db, 22)

  db.update("profile_fields", "field_id", blank, field_required: 1)
  raise "Required nonblank parallel field manufactured" if adapter.write(archived, member: 20, issue: issue)
  raise "Incomplete profile row created" if profile_row?(db, 20)
  db.update("profile_fields", "field_id", blank, field_required: 0)

  raise "Matching inactive text value failed" unless adapter.write(archived, member: 20, issue: issue)
  values = db.query("SELECT pf_about,pf_blank_required,pf_visible,pf_staff_note FROM {prefix}profile_fields_data WHERE user_id=20").rows
  raise "Restoration or blank initialization changed unrelated data" unless values == [["Café &amp; film", "", "", ""]]
  raise "Identical retry failed" unless adapter.write(archived, member: 20, issue: issue)
  raise "Existing field overwritten" if adapter.write(archived.merge("value" => "Different value"), member: 20, issue: issue)
  raise "Value changed after refused overwrite" unless db.query("SELECT pf_about FROM {prefix}profile_fields_data WHERE user_id=20").rows == [["Café &amp; film"]]

  db.insert("profile_fields_data", user_id: 21, pf_about: "", pf_blank_required: "", pf_visible: "Unrelated existing value")
  raise "Existing empty private field was not restored" unless adapter.write(archived, member: 21, issue: issue)
  raise "Existing public field was touched" unless db.query("SELECT pf_about,pf_visible FROM {prefix}profile_fields_data WHERE user_id=21").rows == [["Café &amp; film", "Unrelated existing value"]]
  raise "Issue output included archived values" if JSON.generate(issues).match?(/Café|Private moderator value|Excluded member value|Extension value|script&gt;|Orphan value|Ambiguous value/)
  puts "#{engine}: custom field definitions, localization, choices, personal visibility, inactive literal restore, defaults, and refusal checks passed"
ensure
  connection.close
end
