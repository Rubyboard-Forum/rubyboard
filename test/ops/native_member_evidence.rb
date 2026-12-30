#!/usr/bin/env ruby
# Member evidence rehearsal on freshly populated private databases. Use only a synthetic socket-only lab.
# DISPOSABLE_TEST=yes TEMPLATE_DB=rb_templates TEMPLATE_PREFIX=qa420 ruby test/ops/native_member_evidence.rb
# APPDIR may point to a separate private copy of the proposed release.
require "json"
require "open3"
require "tmpdir"
require "pathname"
require "set"
require "securerandom"
require "trilogy"
app = Pathname.new(ENV.fetch("APPDIR", File.expand_path("../..", __dir__))).realpath
%w[board_transfer board_transfer/database board_move board_move/package board_move/native_accounts board_move/native_member_evidence board_move/native_history_store].each do |library|
  require app.join("lib", library).to_s
end
cli = app.join("bin", "forum-move").to_s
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

# Only schema definitions and a few stock configuration catalog tables
# from the previous isolated synthetic fixtures are reused. New users,
# forums and contacts are created only within the new disposable schema.
def clone_fixture(db, conn, template, prefix, engine)
  rows = conn.query("SELECT table_name FROM information_schema.tables WHERE table_schema='#{template}' AND table_type='BASE TABLE'").rows.flatten
  names = rows.filter_map { |name| name.delete_prefix(prefix) if name.start_with?(prefix) }.reject { |name| name.start_with?("rubyboard_") }
  names.each do |table|
    check(/\A[a-zA-Z0-9_]+\z/.match?(table), "Unexpected schema table name")
    db.query("CREATE TABLE {prefix}#{table} LIKE #{template}.#{prefix}#{table}")
    db.query("ALTER TABLE {prefix}#{table} ENGINE=InnoDB")
  end
  catalogs = if engine.start_with?("phpbb")
    { "groups" => "WHERE group_name IN ('GUESTS','REGISTERED','REGISTERED_COPPA','GLOBAL_MODERATORS','ADMINISTRATORS','BOTS','NEWLY_REGISTERED')", "acl_options" => "", "config" => "" }
  elsif engine.start_with?("smf")
    { "membergroups" => "WHERE id_group<=7", "settings" => "" }
  else
    { "usergroups" => "WHERE gid<=7", "settings" => "" }
  end
  catalogs.each do |table, filter|
    db.query("INSERT INTO {prefix}#{table} SELECT * FROM #{template}.#{prefix}#{table} #{filter}")
  end
  # Some lab templates contain only the installer tables. Reserve the
  # stock group IDs before assigning this test's new inert membership.
  db.query("ALTER TABLE {prefix}#{catalogs.keys.first} AUTO_INCREMENT=30")
  if engine.start_with?("phpbb")
    db.query("ALTER TABLE {prefix}users AUTO_INCREMENT=10")
    db.query("UPDATE {prefix}config SET config_value='photos' WHERE config_name='upload_path'")
    db.query("UPDATE {prefix}config SET config_value='faces' WHERE config_name='avatar_path'")
  elsif engine.start_with?("smf")
    db.query("UPDATE {prefix}settings SET value='photos' WHERE variable='attachmentUploadDir'")
    db.query("UPDATE {prefix}settings SET value='faces' WHERE variable IN ('custom_avatar_dir','avatar_directory')")
    db.query("UPDATE {prefix}settings SET value='0' WHERE variable IN ('recycle_board','recycle_enable')")
  else
    db.query("UPDATE {prefix}settings SET value='./photos' WHERE name='uploadspath'")
    db.query("UPDATE {prefix}settings SET value='faces' WHERE name='avatardir'")
  end
end

# These strings may occur in the private member rows only, never in the
# CLI review, receipt, issue descriptions or readable native history.
CONTACT = "source+%d@private-mail.test".freeze
OLD_HANDLE = "Málaga & Littéraire %d".freeze
NEW_CONTACT = "replaced@private-mail.test".freeze
NEAR_MATCH = "rb-0123456789ab-0@example.invalid".freeze
RESERVED = "rb-0123456789ab-999@example.invalid".freeze
NAME_CASE = "rb-0123456789aB-12@example.invalid".freeze
NOSHARE = /PrivateLogin|private-mail|Litt.raire|Málaga|Litt\\u00e9raire|example\.invalid|ArchiveUser|NativeEdit|RenamedOwner|SealedTail|PrivateDescription/i

def fixture(dir, stamp, size, engine)
  package = BoardMove::Package.new(dir)
  package.write("rubyboard") do |out|
    BoardTransfer.new_file(out.discussions) do |file|
      writer = BoardTransfer::Writer.new(file, "rubyboard")
      writer.add("forum", id: 1, name: "Fixture board")
      writer.add("topic", id: 1, title: "Fixture topic", pinned: false, locked: false)
      writer.add("post", id: 1, author: 1, name: "ArchiveUser1", time: stamp, body: "Synthetic public text")
      writer.finish
    end
    out.add("section", id: 1, name: "Fixture group", position: 1)
    out.add("branch", id: 1, section: 1, parent: 0, position: 1, description: "", access: "staff")
    1.upto(size) do |id|
      fields = { email: CONTACT % id, original_name: OLD_HANDLE % id }
      case id
      when 2 then fields = {}
      when 3 then fields = { email: "" }
      when 4 then fields = { email: "  \t ", original_name: OLD_HANDLE % id }
      when 5 then fields = { email: nil }
      when 6 then fields = { email: CONTACT % id } # Name collision at destination.
      when 7 then fields = { email: CONTACT % id }
      when 8 then fields = { email: RESERVED }
      when 17 then fields = { email: NEAR_MATCH }
      when 18 then fields = { email: NAME_CASE }
      end
      fields[:archived_signature] = "SealedTail #{id}" if [1, 6].include?(id)
      out.add("member", id: id, name: "ArchiveUser#{id}", time: stamp, signature: "",
        status: { 20 => "restricted", 21 => "guest" }.fetch(id, "active"), **fields)
    end
    [1, 6].each do |id|
      out.add("profile_archive", member: id, engine: engine.start_with?("phpbb") ? "mybb18" : "phpbb33",
        field: "review", label: "Private field", value: "PrivateDescription #{id}", personal: false,
        fingerprint: "a" * 64)
    end
    # Memberships are applied after initial account insertion. A profile
    # fingerprint must reflect this final, intentionally updated state.
    out.add("access_group", id: 8, table: "groups", name: "Film Club", data: {})
    out.add("access_member", table: "memberships", member: 1, group: 8, active: true,
      data: { "member_id" => 1, "group_id" => 8 })
  end
  package.approval
end

def approval(text)
  text[/APPLY=([a-f0-9]{64})/, 1] || raise("Missing approval")
end

def check_fields(row, email, original)
  check(!row.key?("original_name") && row.values_at("email", "earlier_name") == [email, original], "Contact or original name mismatch at member #{row.fetch("id")}")
end

schema = "rb_evidence_#{SecureRandom.hex(8)}"
connection.query("CREATE DATABASE #{schema} CHARACTER SET utf8mb4")
begin
  connection.query("USE #{schema}")
  profiles.each do |engine, suffix|
    prefix = "evidence_#{suffix}_"
    db = BoardTransfer::Database.new(connection, prefix)
    clone_fixture(db, connection, template, "#{base}#{suffix}_", engine)
    table, pk, name, created, field, role, inactive, active = case engine
    when "mybb18" then ["users", "uid", "username", "regdate", "email", "usergroup", 7, 2]
    when "smf20", "smf21" then ["members", "id_member", "member_name", "date_registered", "email_address", "is_activated", 10, 1]
    else ["users", "user_id", "username", "user_regdate", "user_email", "user_type", 1, 0]
    end
    stamp = Time.now.to_i - 120
    # Force one real collision. The unrelated existing account must never
    # receive the new arrival's contact or historical handle.
    prior = BoardMove::NativeAccounts.new(db, engine, SecureRandom.hex(32))
    existing = prior.add("id" => 1, "name" => "ArchiveUser6", "time" => stamp - 100, "status" => "restricted")
    db.update(table, pk, existing, field => CONTACT % 100)
    second = prior.add("id" => 2, "name" => "ArchiveUser20", "time" => stamp - 100, "status" => "restricted")
    db.update(table, pk, second, field => CONTACT % 101)
    native_names = {}
    if engine.start_with?("smf")
      # Actual stock SMF rows can separate login identity from public name.
      examples = [
        ["PrivateLogin Café &amp;", "PublicStockOne", active, CONTACT % 201, "PrivateLogin Café &amp;"],
        ["PublicStockTwo", "PublicStockTwo", active, CONTACT % 202, nil],
        ["PrivateLoginDisabled", "PublicStockThree", inactive, CONTACT % 203, nil],
        ["PrivateLoginPlaceholder", "PublicStockFour", active, RESERVED, nil],
        ["rb012abc_987", "PublicStockFive", active, CONTACT % 205, nil],
        ["PrivateLogin\0Bad", "PublicStockSix", active, CONTACT % 206, nil],
        ["PrivateLogin" + "x" * 68, "PublicStockSeven", active, CONTACT % 207, "PrivateLogin" + "x" * 68]
      ]
      examples.each_with_index do |(login, display, state, email, earlier), index|
        id = prior.add("id" => index + 3, "name" => "StockAccount#{index}", "time" => stamp - 100, "status" => "restricted")
        db.update(table, pk, id, name => login, "real_name" => display, role => state, field => email)
        native_names[id] = [display, BoardMove::MemberEvidence.contact(email), earlier]
      end

      # A reduced schema must neither execute a missing-column query nor
      # choose a login from duplicate/oversized native rows.
      reduced = BoardTransfer::Database.new(connection, "#{prefix}reduced_")
      reduced.query("CREATE TABLE {prefix}members (id_member INT,real_name VARCHAR(255),is_activated TINYINT) ENGINE=InnoDB")
      reduced.insert("members", id_member: 1, real_name: "PublicReduced", is_activated: 1)
      no_history = Object.new
      def no_history.member_evidence(_ids) = {}
      def no_history.member_evidence_claimed?(_id) = false
      warnings = []
      warn = ->(*args) { warnings << args }
      evidence = BoardMove::NativeMemberEvidence.new(reduced, engine, no_history, issue: warn)
      evidence.page(Set[1])
      check(!evidence.fields(1, CONTACT % 208).key?(:earlier_name) && warnings.one?, "Absent login column was not safely omitted")
      reduced.query("ALTER TABLE {prefix}members ADD member_name TEXT")
      reduced.update("members", "id_member", 1, member_name: "PrivateLoginAmbiguous")
      reduced.insert("members", id_member: 1, real_name: "PublicReduced", is_activated: 1, member_name: "PrivateLoginOther")
      reduced.insert("members", id_member: 2, real_name: "PublicLong", is_activated: 1, member_name: "PrivateLogin" + "x" * 200)
      warnings.clear
      evidence = BoardMove::NativeMemberEvidence.new(reduced, engine, no_history, issue: warn)
      evidence.page(Set[1, 2])
      [1, 2].each { |member| check(!evidence.fields(member, CONTACT % 208).key?(:earlier_name), "Ambiguous or oversized SMF login leaked") }
      check(warnings.size == 2 && warnings.none? { |row| JSON.generate(row).match?(NOSHARE) }, "Malformed login warnings missing or disclosed text")
      reduced.query("ALTER TABLE {prefix}members MODIFY member_name BLOB")
      reduced.query("INSERT INTO {prefix}members (id_member,real_name,is_activated,member_name) VALUES (3,'PublicBinary',1,X'FF')")
      warnings.clear
      evidence = BoardMove::NativeMemberEvidence.new(reduced, engine, no_history, issue: warn)
      evidence.page(Set[3])
      check(!evidence.fields(3, CONTACT % 208).key?(:earlier_name) && warnings.one?, "Malformed binary login was not safely omitted")
      reduced.query("DROP TABLE {prefix}members")
    end
    Dir.mktmpdir("evidence-") do |dir|
      root = Pathname.new(dir).realpath
      folder = ->(name) { root.join(name).tap { |path| path.mkdir(0o700) } }
      media, input = folder.call("media"), folder.call("input")
      %w[photos faces].each { |name| media.join(name).mkdir(0o700) }
      key_file = root.join("history")
      BoardMove::HistoryCipher.generate(key_file)
      key = BoardMove::HistoryCipher.load!(key_file.to_s)
      # Cross both the 64-record proof writer and the 250-member
      # recovery page in one profile without slowing every rehearsal.
      size = engine == "phpbb33" ? 260 : 22
      tag = fixture(input, stamp, size, engine)[0, 12]
      run = lambda do |action, path, apply: nil, protected: true, reject: nil, receipt: nil, member: nil, offline: true|
        env = { "DB_NAME" => schema, "OFFLINE_COPY" => offline ? "yes" : nil, "PROFILE_MEMBER" => member&.to_s, "PREFIX" => prefix, "MEDIA_ROOT" => media.to_s,
          "HISTORY_KEY_FILE" => protected ? key_file.to_s : nil, "APPLY" => apply, "RECEIPT" => receipt&.to_s }
        args = action == "inspect" ? [action, path.to_s] : [action, engine, path.to_s]
        output, error, status = Open3.capture3(env, cli, *args)
        check(!(output + error).match?(NOSHARE), "#{engine} CLI #{action} exposed private details")
        check(reject ? !status.success? && reject.match?(error) : status.success?, "#{engine} CLI #{action} failed unexpectedly")
        output
      end
      read = lambda do |label, protected: true|
        path = folder.call(label)
        run.call("read", path, protected: protected)
        run.call("inspect", path, protected: protected)
        members = {}
        issues = []
        archived = {}
        BoardMove::Package.new(path).each do |row|
          case row["type"]
          when "member"
            check(!members.key?(row["id"]), "Duplicate member")
            members[row["id"]] = row
          when "profile_archive"
            archived[row["member"]] = row["value"] if row["field"] == "review"
          when "issue"
            check(!JSON.generate(row).match?(NOSHARE), "Member data in warning")
            issues << row if row["kind"] == "member_evidence"
          when "history"
            check(row.dig("record", "kind") != "member_evidence", "Member evidence became moderation history")
          end
        end
        [members, issues, archived]
      end

      run.call("inspect", input, protected: false)
      trial = run.call("write", input, protected: false)
      warnings = trial.lines.filter_map { |line| JSON.parse(line) if line.start_with?("{") }
      check(warnings.one? { |row| row["kind"] == "member_evidence" }, "#{engine} missing aggregate no-history warning")
      old = approval(trial)
      run.call("prepare-history", key_file)
      db = BoardTransfer::Database.new(connection, prefix)
      empty = -> { db.query("SELECT COUNT(*) FROM {prefix}rubyboard_history").rows == [[1]] &&
        db.query("SELECT #{pk} FROM {prefix}#{table} ORDER BY #{pk}").rows.flatten == ([existing, second] + native_names.keys).sort }
      trial = run.call("write", input)
      accepted = approval(trial)
      check(old != accepted && empty.call, "Unbound review or trial wrote data")
      run.call("write", input, apply: old, reject: /changed/i)
      check(empty.call, "Rejected write left data")
      receipt = root.join("receipt.jsonl")
      run.call("write", input, apply: accepted, receipt: receipt)
      check(receipt.file? && !receipt.read.match?(NOSHARE), "Receipt unavailable or exposed private data")
      records = receipt.readlines.map { |line| JSON.parse(line) }
      check(records.first["approval"] == accepted && records.last["complete"] == true, "Incomplete receipt")
      ids = records.select { |row| row["kind"] == "member" }.to_h { |row| row.values_at("source", "destination") }
      check(ids.keys.sort == (1..size).to_a && ids.values.uniq.size == size && (ids.values & [existing, second]).empty?, "Incorrect member mappings")
      native = -> { db.query("SELECT #{pk},#{name},#{field},#{role} FROM {prefix}#{table}").rows.to_h { |id, *row| [id, row] } }
      baseline = native.call
      aliases = [6, 20].to_h { |source| [source, "rb#{tag[0, 6]}_#{source}"] }
      check(baseline.fetch(existing) == ["ArchiveUser6", CONTACT % 100, inactive], "Existing member overwritten")
      ids.each do |source, destination|
        expected = aliases.fetch(source, "ArchiveUser#{source}")
        check(baseline.fetch(destination) == [expected, "rb-#{tag}-#{source}@example.invalid", inactive],
          "#{engine} native account contact, state or handle changed")
      end
      if engine.start_with?("phpbb")
        check(db.query("SELECT COUNT(*) FROM {prefix}user_group WHERE user_id=#{ids[1]}").rows == [[1]], "Missing membership")
      else
        groups = engine == "mybb18" ? "additionalgroups" : "additional_groups"
        added = db.query("SELECT #{groups} FROM {prefix}#{table} WHERE #{pk}=#{ids[1]}").rows.dig(0, 0)
        check(added.to_i.positive?, "Missing additional group")
      end
      check(db.query("SELECT entry FROM {prefix}rubyboard_history").rows.flatten.none? { |s| s.match?(NOSHARE) }, "Unsealed history")
      check_history = JSON.parse(run.call("check-history", key_file)).fetch("history")
      original, _, archived = read.call("initial")
      [1, 6].each do |source|
        check(original.fetch(ids[source])["archived_signature"] == "SealedTail #{source}" &&
          archived[ids[source]] == "PrivateDescription #{source}", "Missing protected profile originals")
      end
      check_fields(original.fetch(existing), CONTACT % 100, nil)
      check_fields(original.fetch(second), CONTACT % 101, nil)
      check(original.size == size + 2 + native_names.size, "Missing account")
      native_names.each do |id, (display, email, earlier)|
        row = original.fetch(id)
        check(row["name"] == display, "Private login became the public name")
        check_fields(row, email, earlier)
      end
      aliases.each { |source, name| check(original.fetch(ids[source])["name"] == name, "Alias changed") }
      ids.each do |source, id|
        row = original.fetch(id)
        check(row["status"] == "restricted", "Account reactivated")
        case source
        when 2, 3, 5, 8, 21 then check_fields(row, nil, nil)
        when 4 then check_fields(row, nil, OLD_HANDLE % source)
        when 6 then check_fields(row, CONTACT % source, "ArchiveUser6")
        when 7 then check_fields(row, CONTACT % source, nil)
        when 17 then check_fields(row, NEAR_MATCH, nil)
        when 18 then check_fields(row, NAME_CASE, nil)
        else check_fields(row, CONTACT % source, OLD_HANDLE % source)
        end
      end
      # No proof for missing, empty, nil or placeholder-only contact,
      # nor for the guest whose contact must stay out of automatic return.
      check(check_history["member_evidence"] == size - 5, "Unnecessary or missing evidence rows")
      # A protected database always needs its own key. Temporarily move
      # the one disposable history table outside this fixture prefix to
      # reproduce a prior ordinary migration with no history at all.
      run.call("read", folder.call("missing-key"), protected: false, reject: /HISTORY_KEY_FILE/)
      db.query("RENAME TABLE {prefix}rubyboard_history TO held_evidence")
      begin
        unprotected, = read.call("without-history", protected: false)
      ensure
        db.query("RENAME TABLE held_evidence TO {prefix}rubyboard_history")
      end
      ids.each_value { |id| check_fields(unprotected.fetch(id), nil, nil) }
      check_fields(unprotected.fetch(existing), CONTACT % 100, nil)
      native_names.each do |id, (display, email, earlier)|
        check(unprotected.fetch(id)["name"] == display, "Unprotected read changed public name")
        check_fields(unprotected.fetch(id), email, earlier)
      end
      run.call("write", input, apply: accepted, reject: /already moved/i)
      check(native.call == baseline, "Return read or repeat write touched accounts")

      db.update(table, pk, ids[9], created => stamp + 1)
      db.update(table, pk, ids[10], role => active)
      db.update(table, pk, ids[11], name => "RenamedOwner")
      db.update(table, pk, ids[11], real_name: "RenamedOwner") if engine.start_with?("smf")
      db.update(table, pk, ids[12], field => NEW_CONTACT)
      if engine.start_with?("smf")
        db.update(table, pk, ids[12], role => active, name => "PrivateLoginStale", real_name: "PublicStale")
        db.update(table, pk, ids[15], role => active, field => NEW_CONTACT, name => "PrivateLoginConflict", real_name: "PublicConflict")
      end
      db.update(table, pk, ids[13], field => "")
      db.query("DELETE FROM {prefix}#{table} WHERE #{pk}=#{ids[14]}")
      db.update(table, pk, ids[16], field => RESERVED)
      db.update(table, pk, ids[17], field => NEAR_MATCH)
      db.update(table, pk, ids[18], field => NAME_CASE)
      db.update(table, pk, ids[19], field => "  ")
      db.update(table, pk, ids[20], real_name: "NativeEdit") if engine.start_with?("smf")
      group = if engine.start_with?("phpbb")
        "group_id"
      elsif engine == "mybb18"
        "displaygroup"
      else
        "id_group"
      end
      db.update(table, pk, ids[22], group => 1)
      # A valid existing protected name has precedence even if the native
      # fields are distinct. Construct one authenticated fixture on a new,
      # still-disabled placeholder with no earlier record.
      if engine.start_with?("smf")
        verified = ids.fetch(2)
        db.update(table, pk, verified, name => "PrivateLoginVerified", real_name: "PublicVerified")
      end
      # Deletion above leaves a real orphan. A second authenticated claim
      # for the same included owner must suppress both sets of evidence.
      db.snapshot(write: true, commit: true) do
        duplicate = nil
        store = BoardMove::NativeHistoryStore.new(db, engine, key)
        store.read(writing: true) do |row|
          next unless row["kind"] == "member_evidence"
          check(row["table"] == "member_evidence" && row["id"] == row["member"], "Misbound member metadata")
          duplicate = row if row["member"] == ids[15]
        end
        check(!duplicate.nil?, "Missing proof for duplicate test")
        store.append(duplicate.merge("origin" => SecureRandom.hex(16)))
        if engine.start_with?("smf")
          # Exactly the existing authenticated baseline, no new digest format.
          raw = db.query("SELECT email_address,is_activated,member_name,date_registered,real_name,id_group,additional_groups FROM {prefix}members WHERE id_member=#{verified}").rows.first
          binding = Digest::SHA256.hexdigest(JSON.generate([engine, verified, *raw]))
          record = { "kind" => "member_evidence", "table" => "member_evidence", "id" => verified, "time" => 0, "member" => verified,
            "data" => { "baseline" => binding, "earlier_name" => "PrivateLoginPreviouslyHeld" } }
          store.append(BoardMove::HistoryRecord.build(record, engine: engine, origin: SecureRandom.hex(16)))
        end
        store.finish
      end
      after_edits = native.call
      changed, issues = read.call("changed")
      check(!changed.key?(ids[14]) && changed.size == size + 1 + native_names.size, "Deleted account returned")
      expected_missing = [9, 10, 11, 13, 16, 19, 22]
      expected_missing << 15 unless engine.start_with?("smf")
      expected_missing.each { |source| check_fields(changed.fetch(ids[source]), nil, nil) }
      if engine.start_with?("smf")
        check_fields(changed.fetch(ids[15]), NEW_CONTACT, nil)
        check_fields(changed.fetch(verified), nil, "PrivateLoginPreviouslyHeld")
        check(changed.fetch(verified)["name"] == "PublicVerified", "Verified earlier name changed public display")
        check(changed.fetch(ids[15])["name"] == "PublicConflict", "Conflicting protected claimant changed the public display name")
        check(changed.fetch(ids[12])["name"] == "PublicStale", "Stale protected claimant changed the public display name")
      end
      native_names.each do |id, (display, email, earlier)|
        check(changed.fetch(id)["name"] == display, "Unrelated public display changed")
        check_fields(changed.fetch(id), email, earlier)
      end
      check_fields(changed.fetch(ids[12]), NEW_CONTACT, nil)
      check_fields(changed.fetch(ids[17]), NEAR_MATCH, nil)
      check_fields(changed.fetch(ids[18]), NAME_CASE, nil)
      if engine.start_with?("smf")
        check_fields(changed.fetch(ids[20]), nil, nil)
        check(changed.fetch(ids[20])["name"] == "NativeEdit", "Real name edit lost")
      else
        check_fields(changed.fetch(ids[20]), CONTACT % 20, OLD_HANDLE % 20)
      end
      check(changed.fetch(ids[11])["name"] == "RenamedOwner", "Current handle lost")
      check_fields(changed.fetch(ids[size]), CONTACT % size, OLD_HANDLE % size) if size > 250
      check_fields(changed.fetch(ids[1]), CONTACT % 1, OLD_HANDLE % 1)
      check_fields(changed.fetch(ids[6]), CONTACT % 6, "ArchiveUser6")
      check_fields(changed.fetch(existing), CONTACT % 100, nil)
      check(issues.any?, "Stale proof warning missing")
      check(native.call == after_edits, "Recovery modified native accounts")
      # Forget only this member's protected profile originals. Confirm
      # selection, approval freshness and all three classes independently.
      archive = -> { db.query("SELECT seq,entry FROM {prefix}rubyboard_history ORDER BY seq").rows }
      intact = archive.call
      forget = ->(member, **opts) { run.call("forget-profile", key_file, member: member, **opts) }
      selected, other = ids.values_at(1, 6)
      forget.call(selected, offline: false, reject: /OFFLINE_COPY/)
      [nil, "0", "-1", "01", "all"].each { |bad| forget.call(bad, reject: /PROFILE_MEMBER/) }
      trial = forget.call(selected)
      check(JSON.parse(trial.lines.first) == { "profile_records" => 3 }, "Wrong profile count")
      token = approval(trial)
      forget.call(other, apply: token, reject: /changed/i)
      forget.call(selected, apply: "0" * 64, reject: /changed/i)
      check(archive.call == intact, "Review or rejected approval changed protected history")
      removed = forget.call(selected, apply: token)
      check(JSON.parse(removed.lines.first) == { "profile_records" => 3 }, "Wrong removal count")
      remaining = archive.call
      check(remaining.size == intact.size - 3, "Incorrect number of protected entries after removal")
      forget.call(selected, apply: token, reject: /changed/i)
      check(archive.call == remaining, "Replay changed history")
      returned, _, fields = read.call("after-removal")
      check_fields(returned.fetch(selected), nil, nil)
      check(!returned.fetch(selected).key?("archived_signature") && !fields.key?(selected), "Removed profile data returned")
      check_fields(returned.fetch(other), CONTACT % 6, "ArchiveUser6")
      check(returned.fetch(other)["archived_signature"] == "SealedTail 6" &&
        fields[other] == "PrivateDescription 6", "Other owner's protected profile changed")
      check(returned.except(selected) == changed.except(selected), "Unrelated member changed after removal")
      check(native.call == after_edits, "Profile removal changed native member fields")
      puts "#{engine}: #{size} members, aliases, membership, placeholders, private contacts, no-key read, approval, rollback, receipt, native edits, stale, deleted and duplicate owners, forget-profile verified"
      puts "#{engine}: stock distinct login retained only as earlier_name; public display unchanged; malformed, generated, disabled, stale and conflicting evidence withheld" if native_names.any?
    end
  end
ensure
  connection.query("DROP DATABASE #{schema}")
  connection.close
end
