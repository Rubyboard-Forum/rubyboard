#!/usr/bin/env ruby
# Use a disposable complete native SMF 2.0/2.1 installer, with InnoDB tables.
# The fixture creates definitions and synthetic values within one rollback.
require "json"
require "set"
require "trilogy"
require_relative "../../lib/board_transfer"
require_relative "../../lib/board_transfer/database"
require_relative "../../lib/board_move"
require_relative "../../lib/board_move/profile_record"
require_relative "../../lib/board_move/smf_profile"

abort "Set DISPOSABLE_TEST=yes for a test database" unless ENV["DISPOSABLE_TEST"] == "yes"
engine = ARGV.fetch(0)
abort "Use smf20 or smf21" unless %w[smf20 smf21].include?(engine)
connection = Trilogy.new(socket: ENV.fetch("DB_SOCKET"), database: ENV.fetch("DB_NAME"),
  username: ENV.fetch("DB_USER"), password: (File.read(ENV["DB_PASSWORD_FILE"]).chomp if ENV["DB_PASSWORD_FILE"]), encoding: "utf8mb4")
db = BoardTransfer::Database.new(connection, ENV.fetch("PREFIX", "smf_"))
db.require_transactional!(%w[custom_fields themes members settings])

begin
  db.snapshot(write: true, commit: false) do
    legacy = engine == "smf20" ? { message_labels: "", openid_uri: "" } : {}
    members = %w[ProfileFixtureA ProfileFixtureB].map do |name|
      db.insert("members", member_name: name, real_name: name, email_address: "#{name.downcase}@example.invalid",
        date_registered: 1, is_activated: 10, passwd: "synthetic", buddy_list: "", signature: "", ignore_boards: "", **legacy)
    end
    source, destination = members
    base = { field_type: "text", field_length: 90, field_options: "", field_desc: "Synthetic field", private: 2,
      mask: "none", show_profile: "forumprofile", default_value: "", enclose: "", show_reg: 0, can_search: 0, show_display: 0 }
    fields = {
      "cust_rbtxt" => [{ field_name: "Private motto" }, "Café &amp; film"],
      "cust_rbsel" => [{ field_name: "Admin choice", field_type: "select", field_options: "Lens &amp; film,Darkroom", private: 3 }, "Lens &amp; film"],
      "cust_rbchk" => [{ field_name: "Private checkbox", field_type: "check", default_value: "0" }, "0"],
      "cust_rbpub" => [{ field_name: "Public text", private: 0 }, "Public data"],
      "cust_rbrex" => [{ field_name: "Custom regex", mask: "regex~abc~" }, "abc"],
      "cust_rbmod" => [{ field_name: "Unknown type", field_type: "multi" }, "Unsupported data"],
      "cust_rbraw" => [{ field_name: "Unsafe text", field_type: "textarea" }, "&lt;/textarea&gt;&lt;script&gt;fixture()&lt;/script&gt;"],
      "cust_rb-alt" => [{ field_name: "Hyphenated key" }, "Original value"],
      "cust_rbdup" => [{ field_name: "Existing value" }, "Replacement value"],
      "cust_rbcac" => [{ field_name: "Stale public cache" }, "Cached private data"],
      "cust_rbdif" => [{ field_name: "Different definition" }, "Original meaning"],
      "cust_rbnon" => [{ field_name: "Searchable private value", can_search: 1 }, "Searchable data"],
      "cust_rbmlt" => [{ field_name: "Private lines", field_type: "textarea", default_value: "4,60" }, "Line one\nLine two"]
    }
    identifiers = fields.to_h do |col, (definition, value)|
      id = db.insert("custom_fields", **base.merge(definition), col_name: col)
      db.insert("themes", id_member: source, id_theme: 1, variable: col, value: value)
      [col, id]
    end
    db.insert("themes", id_member: source, id_theme: 2, variable: "cust_rb-alt", value: "Alternate theme data")
    db.insert("themes", id_member: destination, id_theme: 2, variable: "cust_rbdup", value: "Keep existing")
    db.insert("themes", id_member: source, id_theme: 1, variable: "cust_orphan", value: "Orphan data")
    db.insert("themes", id_member: 7_000_000, id_theme: 1, variable: "cust_rbtxt", value: "Missing owner data")
    # The keyset reader must cross its 250-row batch boundary. A legacy mod's
    # orphaned value names need bounded stable transfer keys, not live fields.
    251.times do |i|
      db.insert("themes", id_member: source, id_theme: 1, variable: "cust_legacy_#{i.to_s.rjust(3, '0')}", value: "Historical orphan")
    end

    adapter = BoardMove::SmfProfile.new(db, engine)
    records, issues = [], []
    report = ->(kind, member, reason) { issues << [kind, member, reason] }
    adapter.read(members: Set.new(members), issue: report) do |row|
      records << BoardMove::ProfileRecord.validate!(row.merge("engine" => engine))
    end
    own = records.select { |row| row["member"] == source }
    raise "Source custom values were omitted or duplicated" unless own.size == fields.size + 253 && own.map { |row| row["field"] }.uniq.size == own.size
    find = ->(col) { own.find { |row| row["field"] == col } or raise "Missing #{col}" }
    fields.each do |col, (_, original)|
      key = col.include?("-") ? "smf_hex_#{col.unpack1('H*')}" : col
      row = find.call(key)
      raise "Raw profile value changed" unless row["value"] == original
    end
    raise "Owner-readable profile field hidden" unless find.call("cust_rbtxt")["personal"] && find.call("cust_rbpub")["personal"]
    %w[cust_rbsel cust_rbmod cust_rbraw cust_orphan].each do |col|
      raise "Private or unsupported value exposed to personal export" if find.call(col)["personal"]
    end
    alternate = own.find { |row| row["value"] == "Alternate theme data" }
    raise "Nonstandard scope lost or exposed" unless alternate && !alternate["personal"] && alternate["field"].start_with?("theme_2_")
    raise "Missing owner omission not reported" unless issues.any? { |kind, member, _| kind == "profile" && member == 7_000_000 }
    raise "Unsupported field inventory missing" unless issues.any? { |_, _, reason| reason.include?("unsupported definition") }
    raise "Issue revealed value" if issues.any? { |_, _, reason| reason.include?("Historical orphan") || reason.include?("fixture()") }

    %w[cust_rbtxt cust_rbsel cust_rbchk cust_rbmlt].each do |key|
      raise "Matching private profile value omitted" unless adapter.write(find.call(key), member: destination, issue: report)
    end
    hyphen_key = "smf_hex_#{'cust_rb-alt'.unpack1('H*')}"
    raise "Hyphenated native field not matched" unless adapter.write(find.call(hyphen_key), member: destination, issue: report)
    %w[cust_rbpub cust_rbrex cust_rbmod cust_rbraw cust_rbnon cust_rbdup cust_orphan].each do |key|
      raise "Unsafe, public or conflicting value accepted: #{key}" if adapter.write(find.call(key), member: destination, issue: report)
    end
    raise "Alternate theme scope restored" if adapter.write(alternate, member: destination, issue: report)
    raise "Translated or changed label accepted" if adapter.write(find.call("cust_rbtxt").merge("label" => "Different"), member: destination, issue: report)
    db.update("custom_fields", "id_field", identifiers.fetch("cust_rbdif"), field_desc: "Changed meaning")
    raise "Mismatched definition accepted" if adapter.write(find.call("cust_rbdif"), member: destination, issue: report)

    cache = engine == "smf20" ? 'a:1:{i:0;a:1:{s:7:"colname";s:10:"cust_rbcac";}}' : '[{"col_name":"cust_\u0072bcac"}]'
    db.query("INSERT INTO {prefix}settings (variable,value) VALUES ('displayFields',CONVERT(X'#{cache.unpack1('H*')}' USING utf8mb4)) ON DUPLICATE KEY UPDATE value=VALUES(value)")
    raise "Stale public display cache accepted" if adapter.write(find.call("cust_rbcac"), member: destination, issue: report)
    db.query("UPDATE {prefix}settings SET value='' WHERE variable='displayFields'")
    raise "Private field with cleared cache omitted" unless adapter.write(find.call("cust_rbcac"), member: destination, issue: report)
    raise "Existing field overwritten" if adapter.write(find.call("cust_rbtxt").merge("value" => "Changed value"), member: destination, issue: report)
    rows = db.query("SELECT id_theme,variable,value FROM {prefix}themes WHERE id_member=#{destination} ORDER BY id_theme,variable").rows
    expected = %w[cust_rbtxt cust_rbsel cust_rbchk cust_rbmlt cust_rb-alt cust_rbcac].map { |key| [1, key, fields.fetch(key).last] }
    expected << [2, "cust_rbdup", "Keep existing"]
    raise "Unexpected native writes" unless rows.sort == expected.sort
  end
  raise "Profile rehearsal left native values" if db.query("SELECT id_field FROM {prefix}custom_fields WHERE col_name='cust_rbtxt'").rows.any?
  no_tables = Struct.new(:table_names).new([])
  unavailable = BoardMove::SmfProfile.new(no_tables, engine)
  unavailable.read(members: Set.new, issue: ->(*) {}) { raise "Unexpected absent-table record" }
  raise "Absent-table write accepted" if unavailable.write({ "member" => 1 }, member: 1, issue: ->(*) {})
  puts "#{engine}: raw native profile inventory, private exact-field restoration, public/stale/mismatched rejection, batch reads and rollback passed"
ensure
  connection.close
end
