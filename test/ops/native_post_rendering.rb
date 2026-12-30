#!/usr/bin/env ruby
require "trilogy"
require "securerandom"
require_relative "../../lib/board_transfer"
require_relative "../../lib/board_transfer/database"
require_relative "../../lib/board_move"
require_relative "../../lib/board_move/native_post_rendering"

profiles = { "phpbb30" => "p30", "phpbb31" => "p31", "phpbb32" => "p32", "phpbb33" => "phpbb",
  "smf20" => "s20", "smf21" => "smf", "mybb18" => "mybb" }
abort "Unknown profile selection" unless (ARGV - profiles.keys).empty?
profiles = profiles.slice(*ARGV) if ARGV.any?
template, base = ENV.values_at("TEMPLATE_DB", "TEMPLATE_PREFIX")
abort "Choose existing synthetic schemas and private socket" unless ENV["DISPOSABLE_TEST"] == "yes" &&
  File.socket?(ENV.fetch("DB_SOCKET")) && template&.match?(/\Arb_[a-z0-9_]{1,48}\z/) && base&.match?(/\Aqa[0-9]+\z/)
connection = Trilogy.new(socket: ENV.fetch("DB_SOCKET"), username: ENV.fetch("DB_USER"),
  password: (File.read(ENV["DB_PASSWORD_FILE"]).chomp if ENV["DB_PASSWORD_FILE"]), encoding: "utf8mb4")
abort "Private socket-only laboratory required" unless connection.query("SELECT @@skip_networking").rows == [[1]]

def check(value, error)
  raise error unless value
end

def rejects
  yield
  raise "Expected invalid native rendering input"
rescue BoardMove::Invalid
  true
end

schema = "rb_post_render52_#{SecureRandom.hex(6)}"
connection.query("CREATE DATABASE #{schema} CHARACTER SET utf8mb4")
begin
  connection.query("USE #{schema}")
  profiles.each do |engine, suffix|
    phpbb = engine.start_with?("phpbb")
    smf = engine.start_with?("smf")
    if phpbb
      post, key, visibility, flag, body = %W[posts post_id #{engine == "phpbb30" ? "post_approved" : "post_visibility"} enable_smilies post_text]
      expected = %w[enable_bbcode enable_smilies enable_magic_url bbcode_uid bbcode_bitfield]
    elsif smf
      post, key, visibility, flag, body = %w[messages id_msg approved smileys_enabled body]
      expected = [flag]
    else
      post, key, visibility, flag, body = %w[posts pid visible smilieoff message]
      expected = [flag]
    end
    tables = smf || phpbb ? [post] : [post, "forums"]
    db = BoardTransfer::Database.new(connection, "render_#{suffix}_")
    tables.each do |table|
      source = "#{base}#{suffix}_#{table}"
      db.query("CREATE TABLE {prefix}#{table} LIKE #{template}.#{source}")
      db.query("ALTER TABLE {prefix}#{table} ENGINE=InnoDB")
      db.query("INSERT INTO {prefix}#{table} SELECT * FROM #{template}.#{source}")
    end
    db = BoardTransfer::Database.new(connection, "render_#{suffix}_")
    warnings = []
    adapter = BoardMove::NativePostRendering.new(db, engine, issue: ->(*args) { warnings << args })
    ids = db.query("SELECT #{key} FROM {prefix}#{post} WHERE #{visibility}=1 ORDER BY #{key}").rows.flatten
    check(ids.size > 1, "Fixture must include published posts")
    rows = adapter.read(ids)
    check(rows.keys.sort == ids.sort && rows.values.all? { |fields| fields.keys.sort == expected.sort }, "Missing native fields")
    check(warnings.empty?, "Stock parser fields were rejected")
    [0, -1, "1", 2**63, nil].each do |bad|
      rejects { adapter.read([bad]) }
      rejects { adapter.write_smileys(bad, true) }
    end
    [1, 0, "true", nil].each { |bad| rejects { adapter.write_smileys(ids.first, bad) } }
    before = tables.to_h do |table|
      [table, db.query("SELECT * FROM {prefix}#{table} ORDER BY #{table == post ? key : 'fid'}").rows]
    end
    id = ids.first
    db.snapshot(write: true, commit: false) do
      original_body = db.query("SELECT #{body} FROM {prefix}#{post} WHERE #{key}=#{id}").rows.first
      if phpbb
        db.update(post, key, id, enable_bbcode: 0, enable_magic_url: 0, enable_smilies: 0, bbcode_uid: "abc123", bbcode_bitfield: "AAg=")
        check(adapter.read([id]) == { id => { "enable_bbcode" => 0, "enable_smilies" => 0,
          "enable_magic_url" => 0, "bbcode_uid" => "abc123", "bbcode_bitfield" => "AAg=" } }, "Raw phpBB parser identity changed")
        %w[enable_bbcode enable_magic_url].each do |unsafe|
          db.update(post, key, id, unsafe => 1)
          check(!adapter.write_smileys(id, true), "Other phpBB parser feature allowed enabling")
          check(adapter.read([id]).fetch(id).fetch("enable_smilies") == 0, "Unsafe write changed smiley flag")
          db.update(post, key, id, unsafe => 0)
        end
      elsif !smf
        forum = db.query("SELECT fid FROM {prefix}posts WHERE pid=#{id}").rows.dig(0,0)
        db.update("forums", "fid", forum, type: "f", linkto: "", allowhtml: 0, allowmycode: 0, allowsmilies: 1)
        { "allowhtml" => 1, "allowmycode" => 1, "allowsmilies" => 0 }.each do |unsafe, value|
          db.update("forums", "fid", forum, unsafe => value)
          check(!adapter.write_smileys(id, true), "Unsafe MyBB forum allowed enabling")
          db.update("forums", "fid", forum, unsafe => 1-value)
        end
        db.update("forums", "fid", forum, linkto: "https://example.invalid/")
        check(!adapter.write_smileys(id, true), "Redirect forum allowed enabling")
        db.update("forums", "fid", forum, linkto: "")
      end

      untouched = adapter.read([id]).fetch(id).except(flag)
      check(adapter.write_smileys(id, false), "Unable to disable native smileys")
      check(adapter.read([id]).fetch(id).fetch(flag) == (phpbb || smf ? 0 : 1), "Incorrect disabled flag")
      check(adapter.write_smileys(id, true), "Unable to enable allowed native smileys")
      check(adapter.read([id]).fetch(id).fetch(flag) == (phpbb || smf ? 1 : 0), "Incorrect enabled flag")
      check(adapter.read([id]).fetch(id).except(flag) == untouched, "Unrelated parser metadata changed")
      check(db.query("SELECT #{body} FROM {prefix}#{post} WHERE #{key}=#{id}").rows.first == original_body, "Native post body changed")

      db.update(post, key, id, flag => 2)
      check(!adapter.read([id]).fetch(id, {}).key?(flag), "Malformed flag read as a guess")
      check(!adapter.write_smileys(id, true), "Malformed flag was overwritten")
      db.update(post, key, id, flag => 0)
      if phpbb
        db.update(post, key, id, bbcode_uid: "x:invalid".byteslice(0,8), bbcode_bitfield: "bad?")
        invalid = adapter.read([id]).fetch(id)
        check(!invalid.key?("bbcode_uid") && !invalid.key?("bbcode_bitfield"), "Malformed parser metadata captured")
        check(invalid.fetch("enable_magic_url") == 0, "Valid parser flag lost with invalid metadata")
      end
      db.update(post, key, id, visibility => 0)
      check(adapter.read([id]).empty? && !adapter.write_smileys(id, false), "Excluded post was selected or changed")
      check(adapter.read([4_000_000_000]).empty? && !adapter.write_smileys(4_000_000_000, true), "Missing post was selected or changed")
    end
    after = tables.to_h do |table|
      [table, db.query("SELECT * FROM {prefix}#{table} ORDER BY #{table == post ? key : 'fid'}").rows]
    end
    check(after == before, "Native parser changes survived rollback")
    check(warnings.any? && warnings.all? { |kind, target, reason| kind == "post_render" &&
      [id, 4_000_000_000].include?(target) && reason.is_a?(String) }, "Issue callback shape was incorrect")

    # Reduced schemas and batch boundaries, with independent synthetic rows.
    reduced = BoardTransfer::Database.new(connection, "reduced_#{suffix}_")
    reduced.query("CREATE TABLE {prefix}#{post} (#{key} INT UNSIGNED NOT NULL, #{visibility} TINYINT NOT NULL, #{flag} TINYINT NOT NULL) ENGINE=InnoDB")
    values = (1..251).map { |i| "(#{i},1,#{i%2})" }.join(",")
    reduced.query("INSERT INTO {prefix}#{post} VALUES #{values}")
    reduced_warnings = []
    reduced_adapter = BoardMove::NativePostRendering.new(reduced, engine, issue: ->(*args) { reduced_warnings << args })
    batch = reduced_adapter.read((1..251).to_a)
    check(batch.size == 251 && batch[250] == { flag => 0 } && batch[251] == { flag => 1 }, "Batch or partial schema values not returned")
    check(reduced_warnings.empty?, "Recognized reduced schema issued warnings")
    reduced.snapshot(write: true, commit: false) do
      check(reduced_adapter.write_smileys(1, false), "Safe disabling unavailable on reduced schema")
      check(reduced_adapter.write_smileys(1, true) == smf, "Enabled where parser/board guard missing")
      reduced.query("INSERT INTO {prefix}#{post} VALUES (2,1,1)")
      check(reduced_adapter.read([2]).empty? && !reduced_adapter.write_smileys(2, false), "Ambiguous post was selected or changed")
    end
    reduced.query("ALTER TABLE {prefix}#{post} MODIFY #{flag} VARCHAR(4) NOT NULL")
    wrong_type = BoardMove::NativePostRendering.new(reduced, engine, issue: ->(*args) { reduced_warnings << args })
    check(wrong_type.read([1]).empty? && !wrong_type.write_smileys(1, false), "Wrong physical type accepted")
    reduced.query("ALTER TABLE {prefix}#{post} DROP COLUMN #{flag}")
    absent = BoardMove::NativePostRendering.new(reduced, engine, issue: ->(*args) { reduced_warnings << args })
    check(absent.read([1]).empty? && !absent.write_smileys(1, true), "Missing optional parser column accepted")
    puts "#{engine}: stock parser flags, safe smiley write, unchanged body/metadata, rollback, 251-ID batch and reduced schema passed"
  end
ensure
  connection.query("DROP DATABASE #{schema}")
  connection.close
end
