#!/usr/bin/env ruby
# Use a synthetic completed cross-profile migration in its disposable lab
# database. Exercise the exact sealed history and native draft rows, using
# transactions that always roll back synthetic edits/deletions.
require "json"
require "set"
require "digest"
require "trilogy"
require_relative "../../lib/board_transfer"
require_relative "../../lib/board_transfer/database"
require_relative "../../lib/board_move"
require_relative "../../lib/board_move/package"
require_relative "../../lib/board_move/native_history"
require_relative "../../lib/board_move/native_post_drafts"

engine, package_path = ARGV
abort "Choose a disposable cross-migration schema" unless ENV["DISPOSABLE_TEST"] == "yes" &&
  /\Arb_draft[0-9]{2}_[0-9]{5}\z/.match?(ENV.fetch("DB_NAME")) && /\Aqa[0-9]{5}(?:p3[012]|phpbb|s20|smf|mybb)_\z/.match?(ENV.fetch("PREFIX")) &&
  %w[phpbb30 phpbb31 phpbb32 phpbb33 smf20 smf21 mybb18].include?(engine) && File.socket?(ENV.fetch("DB_SOCKET"))
connection = Trilogy.new(socket: ENV.fetch("DB_SOCKET"), database: ENV.fetch("DB_NAME"), username: ENV.fetch("DB_USER"),
  password: (File.read(ENV["DB_PASSWORD_FILE"]).chomp if ENV["DB_PASSWORD_FILE"]), encoding: "utf8mb4")
abort "Use the private socket-only lab" unless connection.query("SELECT @@skip_networking").rows == [[1]]
db = BoardTransfer::Database.new(connection, ENV.fetch("PREFIX"))
source = BoardMove::Package.new(package_path)
key = BoardMove::HistoryCipher.load!
ENV["PRESERVE_DRAFTS"] = "yes"

class DraftCollector
  attr_reader :history_key, :drafts, :files
  def initialize(key)
    @history_key, @drafts, @files = key, [], []
  end
  def add(kind, **row)
    @drafts << row.merge("type" => kind) if kind == "draft"
  end
  def image(kind, bytes, **fields)
    raise "Unexpected media in draft fixture" unless kind == "draft_file"
    @files << fields.transform_keys(&:to_s).merge("type" => kind, "file" => Digest::SHA256.hexdigest(bytes))
  end
  def add_history(*) = nil
end

def check(value, error)
  raise error unless value
end

members, forums, topics, posts = Set.new, Set.new, Set.new, Set.new
parents = {}
forum = nil
BoardTransfer::Reader.new(source.discussions).each do |row|
  case row["type"]
  when "forum" then forum = row["id"]; forums << forum
  when "topic" then topics << row["id"]; parents[row["id"]] = forum
  when "post" then posts << row["id"]
  end
end
expected_drafts, expected_files = [], []
source.each do |row|
  case row["type"]
  when "member" then members << row["id"]
  when "draft" then expected_drafts << row
  when "draft_file" then expected_files << row
  end
end
check(expected_drafts.size >= 3, "Expected a complete synthetic cross migration")
read = lambda do |included_members: members, included_forums: forums, included_topics: topics|
  collector = DraftCollector.new(key)
  history = BoardMove::NativeHistory.new(db, engine, collector)
  history.export(members: included_members, forums: included_forums, topics: included_topics, posts: posts, issue: ->(*) {})
  owners = BoardMove::NativePostDrafts.new(db, engine, issue: ->(*) {}).export(collector, history: history,
    members: included_members, forums: included_forums, topics: included_topics, parents: parents)
  [collector, owners]
end
fingerprints = ->(rows) { rows.sort_by { |row| row.fetch("id") } }
begin
  before, live = db.snapshot { read.call }
  check(fingerprints.call(before.drafts) == fingerprints.call(expected_drafts), "Protected draft originals changed")
  held = expected_files.select { |file| file.fetch("id") >= 2**62 || engine == "smf20" }
  check(fingerprints.call(before.files) == fingerprints.call(held), "Protected draft attachment checksums or ownership changed")
  file_parent = held.first && before.drafts.find { |draft| draft["id"] == held.first["draft"] }
  draft = file_parent || before.drafts.first
  owner = draft.fetch("member")
  old_archive = db.query("SELECT seq,SHA2(entry,256) FROM {prefix}rubyboard_history ORDER BY seq").rows

  # Removing an account or destination from this source snapshot must
  # exclude its private originals and files, without hiding unrelated drafts.
  excluded, _ = db.snapshot { read.call(included_members: members - [owner]) }
  check(excluded.drafts.none? { |row| row["member"] == owner } && excluded.files.empty?, "Excluded owner retained a private draft or its file")
  excluded, _ = db.snapshot { read.call(included_forums: forums - [draft["forum"]]) }
  check(excluded.drafts.none? { |row| row["forum"] == draft["forum"] } && excluded.files.empty?, "Excluded destination retained a draft or file")

  account_table, member_key, date_key = if engine.start_with?("smf")
    %w[members id_member date_registered]
  elsif engine == "mybb18"
    %w[users uid regdate]
  else
    %w[users user_id user_regdate]
  end
  db.snapshot(write: true) do
    db.query("UPDATE {prefix}#{account_table} SET #{date_key}=#{date_key}+1 WHERE #{member_key}=#{owner}")
    changed, = read.call
    unless live.key?(draft["id"])
      check(changed.drafts.none? { |row| row["member"] == owner }, "Archive-only drafts survived a different account identity")
    end
    check(changed.files.empty?, "Draft attachment survived reused account identity")
  end

  if live.key?(draft["id"])
    table, id_key, body_key, owner_key = if engine == "smf21"
      %w[user_drafts id_draft body id_member]
    elsif engine == "mybb18"
      %w[posts pid message uid]
    else
      %w[drafts draft_id draft_message user_id]
    end
    id = draft.fetch("id")
    new_body = engine.start_with?("phpbb") && %w[phpbb32 phpbb33].include?(engine) ? "<t>Edited synthetic body</t>" : "Edited synthetic body"
    affected_hashes = before.files.select { |file| file["draft"] == id }.map { |file| file["file"] }.to_set
    db.snapshot(write: true) do
      db.update(table, id_key, id, body_key => new_body)
      changed, = read.call
      check(changed.drafts.any? { |row| row["id"] == id && row["body"] == "Edited synthetic body" }, "Edited native draft was replaced by stale archive")
      check(changed.files.none? { |file| affected_hashes.include?(file["file"]) }, "Stale held bytes followed an edited native draft")
      check(changed.files.count == before.files.count - affected_hashes.size, "Unrelated draft files were lost")
    end
    db.snapshot(write: true) do
      other = (members - [owner]).first
      db.update(table, id_key, id, owner_key => other)
      changed, = read.call
      check(changed.files.none? { |file| affected_hashes.include?(file["file"]) }, "Stale held bytes followed a new native draft owner")
    end
    db.snapshot(write: true) do
      db.query("DELETE FROM {prefix}#{table} WHERE #{id_key}=#{id}")
      changed, = read.call
      check(changed.drafts.none? { |row| row["id"] == id } && changed.files.none? { |file| affected_hashes.include?(file["file"]) }, "Deleted draft or held bytes resurrected")
      check(changed.files.count == before.files.count - affected_hashes.size, "Unrelated files were lost when a draft disappeared")
    end
    # Create a separately retained original with an already-ended cutoff
    # corresponding to an unchanged live draft. Recovery must not renew it.
    db.snapshot(write: true) do
      stamp = Time.now.to_i - 60
      original = draft.merge("id" => 991, "time" => stamp, "subject" => "Expired synthetic original", "body" => "Private expired text", "topic" => 0, "markup" => "bbcode").except("expires_at", "question", "options", "days")
      adapter = BoardMove::PostDraft.adapter(db, engine)
      native = adapter.write(original, issue: ->(*) {})
      check(native, "Could not seed live expiry fixture")
      archive = BoardMove::NativeForumArchive.new(db, engine, issue: ->(*) {})
      history = BoardMove::NativeHistory.new(db, engine, DraftCollector.new(key))
      history.prepare
      archive.save(history, original.merge("expires_at" => stamp + 1), native: native)
      archive.save_file(history, { "type" => "draft_file", "id" => 991, "draft" => 991, "time" => stamp, "name" => "expired.txt", "released" => false }, "Expired fixture".b)
      history.finish
      expired, owners = read.call
      check(expired.drafts.none? { |row| row["id"] == native } && !owners.key?(native), "Original forum draft deadline was renewed")
      check(expired.files.none? { |file| file["name"] == "expired.txt" }, "Expired draft attachment returned")
    end
  end
  # An explicit original deadline must never be extended by a live editor
  # which lacks an enforceable equivalent. Exercise the normal private
  # draft writer, including SMF's earlier local deadline.
  db.snapshot(write: true) do
    stamp = Time.now.to_i - 60
    original = draft.merge("id" => 992, "time" => stamp, "subject" => "Earlier synthetic deadline", "body" => "Private deadline text", "topic" => 0, "markup" => "bbcode", "expires_at" => stamp + 600).except("question", "options", "days")
    accounts = Struct.new(:ids) { def guest?(_) = false }.new({ owner => owner })
    maps = { accounts: accounts, topics: {}, forums: { draft["forum"] => draft["forum"] }, parents: {} }
    history = BoardMove::NativeHistory.new(db, engine, DraftCollector.new(key))
    history.prepare
    writer = BoardMove::NativePostDrafts.new(db, engine, issue: ->(*) {})
    writer.register(original)
    writer.write(original, **maps, history: history)
    check(writer.file_target("draft" => original["id"]).nil?, "Earlier source deadline was placed in a live native editor")
    history.finish
    returned, returned_owners = read.call
    recovered = returned.drafts.find { |row| row["subject"] == original["subject"] }
    check(recovered && recovered["expires_at"] == original["expires_at"] && !returned_owners.key?(recovered["id"]), "Earlier original deadline or protected-only destination lost")
  end
  if engine == "smf21"
    db.snapshot(write: true) do
      stamp = Time.now.to_i - 60
      adapter = BoardMove::PostDraft.adapter(db, engine)
      local = adapter.configured_deadline(stamp)
      check(local && local > Time.now.to_i, "Expected a finite synthetic SMF retention policy")
      original = draft.merge("id" => 993, "time" => stamp, "subject" => "Earlier native cutoff", "body" => "Private cutoff text", "topic" => 0, "markup" => "bbcode", "expires_at" => local + 3600).except("question", "options", "days")
      accounts = Struct.new(:ids) { def guest?(_) = false }.new({ owner => owner })
      history = BoardMove::NativeHistory.new(db, engine, DraftCollector.new(key))
      history.prepare
      writer = BoardMove::NativePostDrafts.new(db, engine, issue: ->(*) {})
      writer.register(original)
      writer.write(original, accounts: accounts, topics: {}, forums: { draft["forum"] => draft["forum"] }, parents: {}, history: history)
      target = writer.file_target("draft" => original["id"])
      check(target, "Compatible earlier SMF cutoff was not stored in the native editor")
      history.finish
      returned, returned_owners = read.call
      recovered = returned.drafts.find { |row| row["subject"] == original["subject"] }
      check(recovered && recovered["expires_at"] == local && returned_owners[recovered["id"]] == owner, "Earlier native cutoff was extended")
    end
  end
  if engine == "smf21"
    stamp = Time.now.to_i - 60
    original = draft.merge("id" => 994, "time" => stamp, "subject" => "Approval-bound cutoff", "body" => "Retained text", "topic" => 0, "markup" => "bbcode", "expires_at" => stamp + 30 * 86_400).except("question", "options", "days")
    accounts = Struct.new(:ids) { def guest?(_) = false }.new({ owner => owner })
    decision = lambda do |days|
      db.snapshot(write: true) do
        db.query("UPDATE {prefix}settings SET value='#{days}' WHERE BINARY variable='drafts_keep_days'")
        history = BoardMove::NativeHistory.new(db, engine, DraftCollector.new(key))
        history.prepare
        writer = BoardMove::NativePostDrafts.new(db, engine, issue: ->(*) {})
        writer.register(original)
        writer.write(original, accounts: accounts, topics: {}, forums: { draft["forum"] => draft["forum"] }, parents: {}, history: history)
        check(writer.file_target("draft" => original["id"]), "Expected native draft under earlier local cutoff")
        writer.approval_input
      end
    end
    first = decision.call(7)
    check(first == decision.call(7) && first != decision.call(8), "Earlier local retention not bound to stable draft approval")
  end
  after, = db.snapshot { read.call }
  check(fingerprints.call(after.drafts) == fingerprints.call(before.drafts) && fingerprints.call(after.files) == fingerprints.call(before.files), "Trial changed protected draft recovery")
  check(db.query("SELECT seq,SHA2(entry,256) FROM {prefix}rubyboard_history ORDER BY seq").rows == old_archive, "Trial changed sealed history")
  puts "#{engine}: #{live.size} live drafts, #{before.drafts.size} originals, #{before.files.size} held files; scope, account identity, #{live.key?(draft['id']) ? 'edit, reassignment, deletion, expiry, ' : ''}deadline policy and rollback verified"
ensure
  connection.close
end
