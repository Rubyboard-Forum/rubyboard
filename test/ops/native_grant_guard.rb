#!/usr/bin/env ruby
# Direct locked-read tests on fresh synthetic native access-table prefixes.
require "trilogy"
require_relative "../../lib/board_transfer"
require_relative "../../lib/board_transfer/database"
require_relative "../../lib/board_move"
require_relative "../../lib/board_move/native_grant_guard"

engine = ARGV.fetch(0)
abort "Use a fresh disposable native privilege prefix" unless ENV["DISPOSABLE_TEST"] == "yes" && %w[phpbb30 phpbb31 phpbb32 phpbb33 mybb18].include?(engine)
prefix = ENV.fetch("PREFIX")
abort "Use a dedicated nonempty prefix" unless /\A[a-zA-Z0-9_]{1,32}\z/.match?(prefix)
connection = Trilogy.new(socket: ENV.fetch("DB_SOCKET"), database: ENV.fetch("DB_NAME"), username: ENV.fetch("DB_USER"),
  password: (File.read(ENV["DB_PASSWORD_FILE"]).chomp if ENV["DB_PASSWORD_FILE"]), encoding: "utf8mb4")

ALLOCATED = { forums: [303], groups: [202], members: [101] }.freeze

def check(value, message)
  raise message unless value
end

def create(db, table, columns)
  db.query("CREATE TABLE {prefix}#{table} (#{columns}) ENGINE=InnoDB")
end

def clean!(db, engine)
  guard = BoardMove::NativeGrantGuard.new(db, engine)
  db.require_transactional!(guard.tables)
  check(db.snapshot(write: true) { guard.check!(**ALLOCATED) }, "Clean native fixture rejected")
end

def stale!(db, engine, table, fields = nil)
  db.snapshot(write: true, commit: false) do
    if block_given?
      yield
    else
      db.insert(table, fields)
    end
    before = db.query("SELECT COUNT(*) FROM {prefix}#{table}").rows
    guard = BoardMove::NativeGrantGuard.new(db, engine)
    begin
      guard.check!(**ALLOCATED)
      raise "Stale #{table} reference accepted"
    rescue BoardMove::Invalid => error
      check(error.message == BoardMove::NativeGrantGuard::ERROR, "Guard leaked native details")
    end
    check(before == db.query("SELECT COUNT(*) FROM {prefix}#{table}").rows, "Guard modified native rows")
  end
  clean!(db, engine)
end

begin
  db = BoardTransfer::Database.new(connection, prefix)
  check(db.table_names.empty?, "Grant guard prefix already exists")
  if engine.start_with?("phpbb")
    create(db, "acl_users", "user_id INT, forum_id INT, auth_option_id INT DEFAULT 0, auth_role_id INT DEFAULT 0, auth_setting TINYINT DEFAULT 0")
    create(db, "acl_groups", "group_id INT, forum_id INT, auth_option_id INT DEFAULT 0, auth_role_id INT DEFAULT 0, auth_setting TINYINT DEFAULT 0")
    create(db, "user_group", "user_id INT, group_id INT, group_leader TINYINT DEFAULT 0, user_pending TINYINT DEFAULT 0")
    create(db, "moderator_cache", "user_id INT DEFAULT 0, group_id INT DEFAULT 0, forum_id INT DEFAULT 0")
    create(db, "forums_access", "user_id INT, forum_id INT, session_id VARCHAR(32) DEFAULT ''")
    create(db, "banlist", "ban_userid INT DEFAULT 0, ban_end INT DEFAULT 0")
    create(db, "users", "user_id INT PRIMARY KEY, group_id INT DEFAULT 0")
    create(db, "acl_options", "auth_option_id INT PRIMARY KEY, auth_option VARCHAR(30)") # not an assignment table
    db = BoardTransfer::Database.new(connection, prefix)
    db.insert("users", user_id: 1, group_id: 1)
    db.insert("users", user_id: 2, group_id: 5)
    db.insert("users", user_id: 101, group_id: 0) # newly allocated, held
    db.insert("acl_groups", group_id: 5, forum_id: 0, auth_role_id: 2)
    db.insert("acl_groups", group_id: 101, forum_id: 2, auth_setting: 1) # user namespace differs
    db.insert("acl_users", user_id: 202, forum_id: 2, auth_setting: 1) # group namespace differs
    db.insert("user_group", user_id: 2, group_id: 5)
    db.insert("moderator_cache", user_id: 2, group_id: 0, forum_id: 2)
    db.insert("forums_access", user_id: 2, forum_id: 2)
    db.insert("banlist", ban_userid: 0) # address ban, no allocated account reference
    clean!(db, engine)
    guard = BoardMove::NativeGrantGuard.new(db, engine)
    check(guard.tables.sort == %w[acl_groups acl_users banlist forums_access moderator_cache user_group users].sort, "Unexpected phpBB locked table list")
    stale!(db, engine, "acl_users", { user_id: 101, forum_id: 0, auth_setting: 1 })
    stale!(db, engine, "acl_users", { user_id: 2, forum_id: 303 }) # deny/role metadata still stale
    stale!(db, engine, "acl_groups", { group_id: 202, forum_id: 0, auth_role_id: 2 })
    stale!(db, engine, "acl_groups", { group_id: 5, forum_id: 303 })
    stale!(db, engine, "user_group", { user_id: 101, group_id: 5 })
    stale!(db, engine, "user_group", { user_id: 2, group_id: 202, user_pending: 1 })
    stale!(db, engine, "moderator_cache", { user_id: 101 })
    stale!(db, engine, "moderator_cache", { group_id: 202 })
    stale!(db, engine, "moderator_cache", { forum_id: 303 })
    stale!(db, engine, "forums_access", { user_id: 101, forum_id: 2 })
    stale!(db, engine, "forums_access", { user_id: 2, forum_id: 303 })
    stale!(db, engine, "banlist", { ban_userid: 101, ban_end: 1 })
    stale!(db, engine, "users", { user_id: 123, group_id: 202 })
    stale!(db, engine, "users") { db.update("users", "user_id", 101, group_id: 5) }
  else
    create(db, "forumpermissions", "fid INT, gid INT, canview TINYINT DEFAULT 0")
    create(db, "moderators", "fid INT, id INT, isgroup TINYINT")
    create(db, "groupleaders", "uid INT, gid INT")
    create(db, "joinrequests", "uid INT, gid INT")
    create(db, "adminoptions", "uid INT PRIMARY KEY, permissions TEXT")
    create(db, "banned", "uid INT, gid INT, oldgroup INT, oldadditionalgroups VARCHAR(200) DEFAULT '', lifted INT DEFAULT 0")
    create(db, "promotions", "originalusergroup VARCHAR(120), newusergroup INT")
    create(db, "users", "uid INT PRIMARY KEY, usergroup INT DEFAULT 7, additionalgroups VARCHAR(200) DEFAULT ''")
    db = BoardTransfer::Database.new(connection, prefix)
    db.insert("users", uid: 1, usergroup: 4)
    db.insert("users", uid: 2, usergroup: 2, additionalgroups: "2020,1202")
    db.insert("users", uid: 101, usergroup: 7) # newly allocated, held
    db.insert("forumpermissions", fid: 2, gid: 2, canview: 1)
    db.insert("moderators", fid: 2, id: 202, isgroup: 0) # user namespace differs
    db.insert("moderators", fid: 2, id: 101, isgroup: 1) # group namespace differs
    db.insert("adminoptions", uid: 0, permissions: "default")
    db.insert("adminoptions", uid: 202, permissions: "user namespace only")
    db.insert("adminoptions", uid: -101, permissions: "group namespace only")
    db.insert("groupleaders", uid: 2, gid: 2)
    db.insert("joinrequests", uid: 2, gid: 2)
    db.insert("banned", uid: 2, gid: 7, oldgroup: 2, oldadditionalgroups: "1202,2020")
    db.insert("promotions", originalusergroup: "2020,1202", newusergroup: 4)
    clean!(db, engine)
    guard = BoardMove::NativeGrantGuard.new(db, engine)
    check(guard.tables.sort == %w[adminoptions banned forumpermissions groupleaders joinrequests moderators promotions users].sort, "Unexpected MyBB locked table list")
    stale!(db, engine, "moderators", { fid: 2, id: 101, isgroup: 0 })
    stale!(db, engine, "moderators", { fid: 2, id: 202, isgroup: 1 })
    stale!(db, engine, "moderators", { fid: 303, id: 2, isgroup: 0 })
    stale!(db, engine, "moderators", { fid: 2, id: 101, isgroup: 2 }) # malformed namespace
    stale!(db, engine, "forumpermissions", { fid: 2, gid: 202 })
    stale!(db, engine, "forumpermissions", { fid: 303, gid: 2, canview: 1 })
    stale!(db, engine, "adminoptions", { uid: 101, permissions: "old user grant" })
    stale!(db, engine, "adminoptions", { uid: -202, permissions: "old group grant" })
    stale!(db, engine, "groupleaders", { uid: 101, gid: 2 })
    stale!(db, engine, "groupleaders", { uid: 2, gid: 202 })
    stale!(db, engine, "joinrequests", { uid: 101, gid: 2 })
    stale!(db, engine, "joinrequests", { uid: 2, gid: 202 })
    stale!(db, engine, "banned", { uid: 101, gid: 7, oldgroup: 4, lifted: 1 })
    stale!(db, engine, "banned", { uid: 2, gid: 202, oldgroup: 2 })
    stale!(db, engine, "banned", { uid: 2, gid: 7, oldgroup: 202 })
    stale!(db, engine, "banned", { uid: 2, gid: 7, oldgroup: 2, oldadditionalgroups: " 0202 " })
    stale!(db, engine, "promotions", { originalusergroup: "202", newusergroup: 4 })
    stale!(db, engine, "promotions", { originalusergroup: "2", newusergroup: 202 })
    stale!(db, engine, "users", { uid: 123, usergroup: 202 })
    stale!(db, engine, "users", { uid: 123, usergroup: 2, additionalgroups: "1,202,3" })
    stale!(db, engine, "users", { uid: 123, usergroup: 2, additionalgroups: "1,-0202,3" })
    stale!(db, engine, "users") { db.update("users", "uid", 101, usergroup: 4) }
    stale!(db, engine, "users") { db.update("users", "uid", 101, additionalgroups: "4") }
  end

  # Only stock columns actually present in a limited native schema should be
  # queried. An unmatched numeric namespace is conservative when ambiguous.
  sparse_prefix = "#{prefix}sparse_"
  sparse = BoardTransfer::Database.new(connection, sparse_prefix)
  check(sparse.table_names.empty?, "Sparse prefix already exists")
  if engine.start_with?("phpbb")
    create(sparse, "users", "user_id INT PRIMARY KEY")
    create(sparse, "acl_groups", "group_id INT")
    sparse = BoardTransfer::Database.new(connection, sparse_prefix)
    clean!(sparse, engine)
    check(BoardMove::NativeGrantGuard.new(sparse, engine).tables == ["acl_groups"], "Absent sparse phpBB fields queried")
    stale!(sparse, engine, "acl_groups", { group_id: 202 })
  else
    create(sparse, "users", "uid INT PRIMARY KEY")
    create(sparse, "moderators", "id INT")
    sparse = BoardTransfer::Database.new(connection, sparse_prefix)
    clean!(sparse, engine)
    check(BoardMove::NativeGrantGuard.new(sparse, engine).tables == ["moderators"], "Absent sparse MyBB fields queried")
    stale!(sparse, engine, "moderators", { id: 101 })
  end
  check(sparse.snapshot(write: true) { BoardMove::NativeGrantGuard.new(sparse, engine).check!(forums: [], groups: [], members: []) }, "Empty allocation rejected")
  begin
    BoardMove::NativeGrantGuard.new(sparse, engine).check!(forums: [0], groups: [], members: [])
    raise "Nonallocated zero identity accepted"
  rescue BoardMove::Invalid => error
    check(error.message == "Invalid allocated native identities", "Invalid identity diagnostic leaked input")
  end
  puts "#{engine}: existing native defaults, allocated identity namespaces, orphan grants and group references, neutral accounts, sparse schemas, rollback and locked read-only checks passed"
ensure
  connection.close
end
