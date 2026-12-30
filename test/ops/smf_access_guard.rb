#!/usr/bin/env ruby
# Use only a fresh, disposable full SMF 2.0 or 2.1 installer schema.
# All synthetic rows are rolled back; the stock groups/boards are retained.
require "trilogy"
require_relative "../../lib/board_transfer"
require_relative "../../lib/board_transfer/database"
require_relative "../../lib/board_move"
require_relative "../../lib/board_move/native_accounts"
require_relative "../../lib/board_move/smf_access_guard"

engine = ARGV.fetch(0)
abort "Use a fresh disposable SMF installer schema" unless ENV["DISPOSABLE_TEST"] == "yes" && %w[smf20 smf21].include?(engine)
connection = Trilogy.new(socket: ENV.fetch("DB_SOCKET"), database: ENV.fetch("DB_NAME"), username: ENV.fetch("DB_USER"),
  password: (File.read(ENV["DB_PASSWORD_FILE"]).chomp if ENV["DB_PASSWORD_FILE"]), encoding: "utf8mb4")
db = BoardTransfer::Database.new(connection, ENV.fetch("PREFIX"))

begin
  guard = BoardMove::SmfAccessGuard.new(db, engine)
  db.require_transactional!(guard.tables)
  abort "Expected fresh installed clone" unless db.query("SELECT COUNT(*) FROM {prefix}members").rows == [[0]] &&
    db.query("SELECT id_group FROM {prefix}membergroups ORDER BY id_group").rows.flatten == (1..8).to_a
  original = guard.tables.to_h { |table| [table, db.query("SELECT COUNT(*) FROM {prefix}#{table}").rows.dig(0, 0)] }
  rejected = []
  db.snapshot(write: true, commit: false) do
    accounts = BoardMove::NativeAccounts.new(db, engine, "synthetic-smf-guard")
    %w[FixtureAdmin FixtureReader].each_with_index do |member, index|
      accounts.add({ "id" => index + 1, "name" => member, "time" => Time.now.to_i - 60 })
    end
    old_member, member = accounts.ids.values_at(1, 2)
    db.update("members", "id_member", old_member, id_group: 1, is_activated: 1)
    group = db.insert("membergroups", group_name: "Fixture group", description: "", min_posts: -1, hidden: 2, group_type: 0, id_parent: -2)
    old_board = db.insert("boards", id_cat: 1, name: "Fixture existing board", description: "", member_groups: "-1,0,2")
    forum = db.insert("boards", id_cat: 1, name: "Fixture held board", description: "", member_groups: "")
    if engine == "smf21"
      db.update("boards", "id_board", forum, deny_member_groups: "-1,0,#{group}")
      db.insert("board_permissions_view", id_group: group, id_board: forum, deny: 1)
    end
    fresh = { forums: [forum], groups: [group], members: [member] }
    raise "Clean stock destination rejected" unless guard.check!(**fresh)

    verify = lambda do |name, &insert|
      db.query("SAVEPOINT smf_guard_fixture")
      begin
        insert.call
        begin
          guard.check!(**fresh)
          raise "Accepted #{name} orphan or unsafe access record"
        rescue BoardMove::Invalid => error
          raise "Unexpected guard failure" unless error.message.include?("conflict with native access references")
          rejected << name
        end
      ensure
        db.query("ROLLBACK TO SAVEPOINT smf_guard_fixture")
        db.query("RELEASE SAVEPOINT smf_guard_fixture")
      end
      raise "Guard failed after removing #{name}" unless guard.check!(**fresh)
    end

    verify.call("group global permission") { db.insert("permissions", id_group: group, permission: "admin_forum", add_deny: 1) }
    verify.call("group board permission") { db.insert("board_permissions", id_group: group, id_profile: 1, permission: "moderate_board", add_deny: 1) }
    verify.call("inherited new group") { db.update("membergroups", "id_group", group, id_parent: 1) }
    verify.call("existing group inherits new group") { db.update("membergroups", "id_group", 4, id_parent: group) }
    verify.call("existing user's primary group") { db.update("members", "id_member", old_member, id_group: group) }
    verify.call("existing user's post group") { db.update("members", "id_member", old_member, id_post_group: group) }
    verify.call("existing user's malformed additional group") { db.update("members", "id_member", old_member, additional_groups: "00#{group}") }
    verify.call("fresh user's staff additional group") { db.update("members", "id_member", member, additional_groups: "1") }
    verify.call("fresh user's primary admin group") { db.update("members", "id_member", member, id_group: 1) }
    verify.call("fresh user's active flag") { db.update("members", "id_member", member, is_activated: 1) }
    verify.call("old board grants fresh group") { db.update("boards", "id_board", old_board, member_groups: "-1,0,#{group}") }
    verify.call("fresh board allow list") { db.update("boards", "id_board", forum, member_groups: "0") }
    verify.call("fresh member direct moderator") { db.insert("moderators", id_board: old_board, id_member: member) }
    verify.call("fresh board direct moderator") { db.insert("moderators", id_board: forum, id_member: old_member) }
    verify.call("fresh group group moderator") { db.insert("group_moderators", id_group: group, id_member: old_member) }
    verify.call("fresh member group moderator") { db.insert("group_moderators", id_group: 2, id_member: member) }
    verify.call("cached board manager") do
      db.query("INSERT INTO {prefix}settings (variable,value) VALUES ('board_manager_groups','1,#{group}') ON DUPLICATE KEY UPDATE value=VALUES(value)")
    end
    verify.call("implicit member management permission") { db.insert("permissions", id_group: 0, permission: "manage_boards", add_deny: 1) }
    verify.call("implicit guest management permission") { db.insert("permissions", id_group: -1, permission: "manage_permissions", add_deny: 1) }
    verify.call("implicit member moderation grant") { db.insert("board_permissions", id_group: 0, id_profile: 1, permission: "moderate_board", add_deny: 1) }
    [-1, 0].each do |audience|
      verify.call("cached implicit board manager #{audience}") do
        db.query("INSERT INTO {prefix}settings (variable,value) VALUES ('board_manager_groups','1,#{audience}') ON DUPLICATE KEY UPDATE value=VALUES(value)")
      end
    end
    db.query("SAVEPOINT smf_guard_denied")
    begin
      db.insert("permissions", id_group: 0, permission: "manage_boards", add_deny: 0)
      db.query("INSERT INTO {prefix}settings (variable,value) VALUES ('board_manager_groups','') ON DUPLICATE KEY UPDATE value=VALUES(value)")
      raise "Denied staff privilege or empty manager list incorrectly rejected" unless guard.check!(**fresh)
    ensure
      db.query("ROLLBACK TO SAVEPOINT smf_guard_denied")
      db.query("RELEASE SAVEPOINT smf_guard_denied")
    end
    verify.call("group request") { db.insert("log_group_requests", id_member: member, id_group: 2, reason: "Synthetic", **(engine == "smf21" ? { act_reason: "" } : {})) }
    verify.call("subscription group") { db.insert("subscriptions", name: "Fixture", cost: "", length: "", id_group: 0, add_groups: group.to_s, email_complete: "") }
    verify.call("paid subscription member") { db.insert("log_subscribed", id_subscribe: 1, id_member: member, old_id_group: 1, pending_details: "") }
    verify.call("old ban subject") { db.insert("ban_items", id_ban_group: 1, id_member: member, hostname: "", email_address: "") }
    if engine == "smf21"
      verify.call("stale allow view for new board") { db.insert("board_permissions_view", id_group: 0, id_board: forum, deny: 0) }
      verify.call("stale allow view for new group") { db.insert("board_permissions_view", id_group: group, id_board: old_board, deny: 0) }
      verify.call("group moderator for fresh board") { db.insert("moderator_groups", id_board: forum, id_group: 2) }
      verify.call("group moderator for fresh group") { db.insert("moderator_groups", id_board: old_board, id_group: group) }
    end
  end
  raise "Guard rehearsal changed stock counts" unless guard.tables.to_h { |table| [table, db.query("SELECT COUNT(*) FROM {prefix}#{table}").rows.dig(0, 0)] } == original
  puts "#{engine}: clean destination and intentional board hold accepted; #{rejected.length} orphan/shadow privilege cases rejected; rolled back"
ensure
  connection.close
end
