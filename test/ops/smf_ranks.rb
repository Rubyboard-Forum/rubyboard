#!/usr/bin/env ruby
# Use stock synthetic installer tables as a read-only template.
# DISPOSABLE_TEST=yes PREFIX=rb_smf_ranks_ TEMPLATE_PREFIX=smfx218_ \
#   ruby test/ops/smf_ranks.rb smf21
require "set"
require "trilogy"
require_relative "../../lib/board_transfer"
require_relative "../../lib/board_transfer/database"
require_relative "../../lib/board_move"
require_relative "../../lib/board_move/native_accounts"
require_relative "../../lib/board_move/smf_ranks"

abort "Choose a disposable synthetic schema" unless ENV["DISPOSABLE_TEST"] == "yes" && %w[smf20 smf21].include?(ARGV.first)
engine = ARGV.first
prefix, template, socket = ENV.values_at("PREFIX", "TEMPLATE_PREFIX", "DB_SOCKET")
abort "Use two distinct prefixes and a local socket" unless [prefix, template].all? { |name| name && /\A[a-zA-Z0-9_]{1,28}\z/.match?(name) } &&
  !prefix.start_with?(template) && !template.start_with?(prefix) && socket&.start_with?("/") && File.socket?(socket)
connection = Trilogy.new(socket: socket, database: ENV.fetch("DB_NAME"), username: ENV.fetch("DB_USER"),
  password: (File.read(ENV.fetch("DB_PASSWORD_FILE")).chomp if ENV["DB_PASSWORD_FILE"]), encoding: "utf8mb4")
abort "Use a socket-only synthetic lab" unless connection.query("SELECT @@skip_networking").rows == [[1]]
db = BoardTransfer::Database.new(connection, prefix)
limited_prefix = "#{prefix}limited_"
limited = BoardTransfer::Database.new(connection, limited_prefix)
abort "Choose unused scratch prefixes" unless db.table_names.empty? && limited.table_names.empty?
legacy = engine == "smf20"
star_col = legacy ? "stars" : "icons"

def check(value, error)
  raise error unless value
end

created, limited_created = [], []
begin
  tables = %w[membergroups members settings]
  tables.each do |table|
    db.query("CREATE TABLE {prefix}#{table} LIKE #{template}#{table}")
    created << table
    db.query("ALTER TABLE {prefix}#{table} ENGINE=InnoDB")
    db.query("INSERT INTO {prefix}#{table} SELECT * FROM #{template}#{table}") unless table == "members"
  end
  db = BoardTransfer::Database.new(connection, prefix)
  stock = tables.to_h { |table| [table, db.query("SELECT * FROM {prefix}#{table}").rows] }
  db.snapshot(write: true, commit: false) do
    accounts = BoardMove::NativeAccounts.new(db, engine, "a" * 64)
    (1..13).each { |id| accounts.add("id" => id, "name" => "Fixture#{id}", "time" => 1_600_000_000 + id, "status" => "active", "signature" => "") }
    member = ->(id) { accounts.ids.fetch(id) }
    # Native group IDs may be greater than usual in upgraded boards.
    # The personal title ID range must be disjoint even from staff groups.
    image = legacy ? "star.gif" : "icon.png"
    automatic = db.insert("membergroups", group_name: "Lens &amp; Film", description: "", min_posts: 950,
      star_col => "12##{image}")
    db.insert("membergroups", id_group: 40_000, group_name: "Custom permission group", description: "", min_posts: -1, star_col => "4##{image}")
    malformed = db.insert("membergroups", group_name: "Malformed decoration", description: "", min_posts: 991,
      star_col => "6#../private.png")
    db.update("members", "id_member", member.call(1), usertitle: "Club &amp; camera", id_group: 1, id_post_group: 4)
    db.update("members", "id_member", member.call(2), usertitle: "Club &amp; camera", id_post_group: 8)
    db.update("members", "id_member", member.call(3), usertitle: "Guide")
    db.update("members", "id_member", member.call(4), usertitle: "&lt;b&gt;Unsafe title&lt;/b&gt;")
    db.update("members", "id_member", member.call(5), usertitle: "Excluded member title")
    db.update("members", "id_member", member.call(6), id_group: 40_000, id_post_group: 8)
    issues = []
    report = ->(*args) { issues << args }
    reader = BoardMove::SmfRanks.new(db, engine, issue: report)
    selected = Set[1, 2, 3, 4, 6].map { |id| member.call(id) }.to_set
    definitions = reader.catalog(members: selected).to_a
    automatic_definitions, personal = definitions.partition { |fields| !fields["minimum"].nil? }
    check(automatic_definitions.size == 7 && automatic_definitions.map { |fields| fields["minimum"] }.sort == [0, 50, 100, 250, 500, 950, 991], "Missing stock automatic post ranks or imported privileged group")
    check(definitions.none? { |fields| [1, 2, 3, 40_000].include?(fields["id"]) || fields["label"].include?("Excluded member") }, "Permission group or excluded title exposed")
    exact = automatic_definitions.find { |fields| fields["id"] == automatic }
    check(exact == { "id" => automatic, "label" => "Lens & Film", "minimum" => 950, "stars" => 12, "image" => image }, "Post-count rank label/decorative evidence changed")
    unsafe = automatic_definitions.find { |fields| fields["id"] == malformed }
    check(unsafe["stars"] == 6 && unsafe["image"] == "" && issues.any? { |_, id, _| id == malformed }, "Unsafe image path propagated or missing issue")
    check(personal.size == 2 && personal.all? { |fields| fields["id"] > 40_000 && fields["stars"] == 0 && fields["image"] == "" }, "Personal title ID conflicts with native permission groups")
    titles = personal.to_h { |fields| [fields["label"], fields["id"]] }
    assigned = reader.assignments(members: selected).to_a.to_h
    check(assigned == { member.call(1) => titles.fetch("Club & camera"), member.call(2) => titles.fetch("Club & camera"), member.call(3) => titles.fetch("Guide") }, "Explicit title linkage changed or permission group was assigned")
    again = BoardMove::SmfRanks.new(db, engine, issue: report).catalog(members: selected).to_a
    check(again == definitions, "Synthetic native title identity is not stable")
    check(issues.any? { |_, id, _| id == member.call(4) } && issues.none? { |_, id, _| id == member.call(5) }, "Unsafe or excluded title handling changed")
    original_groups = db.query("SELECT * FROM {prefix}membergroups ORDER BY id_group").rows
    identity = -> { db.query("SELECT id_member,email_address,member_name,date_registered,is_activated,id_group,id_post_group,additional_groups,posts,instant_messages,unread_messages FROM {prefix}members ORDER BY id_member").rows }
    original_members = identity.call
    writer = BoardMove::SmfRanks.new(db, engine, issue: report, tag: "a" * 12)
    check(writer.install(exact) == automatic, "Exact automatic rank cannot be reused")
    check(!writer.install(exact.merge("label" => "Different title")) && !writer.install(exact.merge("minimum" => 9000)) &&
      !writer.install(exact.merge("image" => "../private.png")), "Unrepresented or unsafe automatic rank was accepted")
    check(!writer.install(unsafe), "A malformed existing decoration counted as an exact match")
    # Neither a reusable stock group nor an invented synthetic ID grants a
    # member a group. Only the exact registered personal title may assign.
    check(!writer.assign(member: member.call(7), rank: automatic) && !writer.assign(member: member.call(7), rank: 2**62), "Permission-bearing group or unknown rank was assigned")
    source_title = { "id" => 90_001, "label" => 'Camera & "Club"', "minimum" => nil, "stars" => 4, "image" => image }
    new_title = writer.install(source_title)
    check(new_title && new_title > 40_000 && writer.install(source_title) == new_title && issues.any? { |_, id, reason| id == source_title["id"] && reason.include?("cannot carry") }, "Partial title-only mapping did not report decorative loss")
    check(writer.assign(member: member.call(7), rank: new_title) && writer.assign(member: member.call(8), rank: new_title), "Fresh special title not installed")
    check(db.query("SELECT usertitle FROM {prefix}members WHERE id_member=#{member.call(7)}").rows == [[CGI.escapeHTML(source_title["label"])]], "Native title was not escaped for raw SMF templates")
    check(!writer.assign(member: member.call(7), rank: new_title), "Repeated assignment rewrote the native title")
    from_destination = BoardMove::SmfRanks.new(db, engine, issue: report).catalog(members: Set[member.call(7), member.call(8)]).find { |fields| fields["minimum"].nil? }
    check(from_destination == source_title.merge("id" => new_title, "stars" => 0, "image" => ""), "Read-back title did not retain exact plain label")
    check(!writer.assign(member: member.call(1), rank: new_title), "Existing personal title overwritten")
    check(identity.call == original_members && db.query("SELECT * FROM {prefix}membergroups ORDER BY id_group").rows == original_groups, "Rank migration modified privileges, account identity or post groups")
    db.update("members", "id_member", member.call(9), email_address: "other@example.invalid")
    db.update("members", "id_member", member.call(10), is_activated: 1)
    db.update("members", "id_member", member.call(11), last_login: 1)
    [9, 10, 11].each { |id| check(!writer.assign(member: member.call(id), rank: new_title), "Existing or active destination accepted") }
    [nil, "b" * 12].each do |wrong_tag|
      unverified = BoardMove::SmfRanks.new(db, engine, issue: report, tag: wrong_tag)
      registered_title = unverified.install(source_title)
      check(registered_title == new_title && !unverified.assign(member: member.call(12), rank: registered_title), "Unverified destination tag accepted")
    end
    check(!writer.install(source_title.merge("id" => 90_002, "label" => "<b>Markup</b>")), "Unsafe title accepted")
    long = source_title.merge("id" => 90_003, "label" => "x" * 51, "stars" => 0, "image" => "")
    long_id = writer.install(long)
    if legacy
      check(long_id && writer.assign(member: member.call(12), rank: long_id), "Legacy native title capacity lost")
    else
      check(!long_id, "Modern title exceeded the stock profile editor's limit")
    end
    db.query("UPDATE {prefix}settings SET value='0' WHERE variable='titlesEnable'")
    disabled = source_title.merge("id" => 90_004, "label" => "Latent personal title", "stars" => 0, "image" => "")
    disabled_id = writer.install(disabled)
    check(disabled_id && writer.assign(member: member.call(13), rank: disabled_id) &&
      db.query("SELECT value FROM {prefix}settings WHERE variable='titlesEnable'").rows == [["0"]] &&
      issues.any? { |_, id, reason| id == disabled["id"] && reason.include?("disabled") }, "Native personal title was globally enabled")
    # A threshold shared by two native permission-bearing groups cannot be
    # adopted as an unambiguous rank, even if one definition looks identical.
    db.insert("membergroups", group_name: "Other post-count group", description: "", min_posts: 950, star_col => "")
    check(!writer.install(exact), "Ambiguous threshold reused as a native rank")
    check(issues.all? { |kind, id, reason| kind == "rank" && id.is_a?(Integer) && !reason.match?(/Club & camera|other@example.invalid/) }, "Rank review exposed private labels or account data")
  end
  tables.each { |table| check(db.query("SELECT * FROM {prefix}#{table}").rows == stock.fetch(table), "Rank fixture escaped native rollback") }
  limited.query("CREATE TABLE {prefix}members (id_member INT PRIMARY KEY,usertitle VARCHAR(255) NOT NULL DEFAULT '') ENGINE=InnoDB")
  limited_created << "members"
  limited = BoardTransfer::Database.new(connection, limited_prefix)
  limited.snapshot(write: true, commit: false) do
    limited.insert("members", id_member: 1, usertitle: "Limited title")
    notes = []
    reader = BoardMove::SmfRanks.new(limited, engine, issue: ->(*args) { notes << args })
    current = reader.catalog(members: Set[1]).to_a.fetch(0)
    check(current["label"] == "Limited title" && current["minimum"].nil? && reader.assignments(members: Set[1]).to_a == [[1, current["id"]]], "Limited title-only schema lost its evidence")
    check(!reader.assign(member: 1, rank: current["id"]) && notes.any?, "Incomplete identity schema assigned a title")
  end
  puts "#{engine}: stock post-count rank evidence, no group grants/assignments, stable personal title IDs and explicit links, safe escaped title restoration, exact automatic reuse, stale/ambiguous identity checks, limits and rollback"
ensure
  limited_created.reverse_each { |table| limited.query("DROP TABLE {prefix}#{table}") }
  created.reverse_each { |table| db.query("DROP TABLE {prefix}#{table}") }
  connection.close
end
