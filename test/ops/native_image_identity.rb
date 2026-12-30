#!/usr/bin/env ruby
# Use a synthetic forum_move fixture with the two photo posts (including
# a guest) and both uploaded avatars. Clone tables to a fresh PREFIX;
# every edit rolls back and the fixture tables are removed.
# DISPOSABLE_TEST=yes PREFIX=rb_image_identity_ TEMPLATE_PREFIX=qa218smf_ \
#   ruby test/ops/native_image_identity.rb smf21
require "trilogy"
require_relative "../../lib/board_transfer"
require_relative "../../lib/board_transfer/database"
require_relative "../../lib/board_move"
require_relative "../../lib/board_move/native_image_identity"

abort "Choose a disposable synthetic native image fixture" unless ENV["DISPOSABLE_TEST"] == "yes" && ARGV.size == 1 && BoardMove::ENGINES.include?(ARGV.first)
engine = ARGV.first
prefix, template, socket = ENV.values_at("PREFIX", "TEMPLATE_PREFIX", "DB_SOCKET")
abort "Use two distinct prefixes and a local socket" unless [prefix, template].all? { |name| name && /\A[a-zA-Z0-9_]{1,34}\z/.match?(name) } &&
  !prefix.start_with?(template) && !template.start_with?(prefix) && socket&.start_with?("/") && File.socket?(socket)
connection = Trilogy.new(socket: socket, database: ENV.fetch("DB_NAME"), username: ENV.fetch("DB_USER"),
  password: (File.read(ENV.fetch("DB_PASSWORD_FILE")).chomp if ENV["DB_PASSWORD_FILE"]), encoding: "utf8mb4")
abort "Use a socket-only lab" unless connection.query("SELECT @@skip_networking").rows == [[1]]
db = BoardTransfer::Database.new(connection, prefix)
abort "Choose an unused scratch prefix" unless db.table_names.empty?

def check(value, error)
  raise error unless value
end

def duplicate_row(db, table, key, id)
  fields = db.query(<<~SQL).rows.flatten - [key]
    SELECT column_name FROM information_schema.columns WHERE table_schema=DATABASE() AND table_name='{prefix}#{table}' ORDER BY ordinal_position
  SQL
  names = fields.map { |field| "`#{field}`" }.join(",")
  db.query("INSERT INTO {prefix}#{table} (#{names}) SELECT #{names} FROM {prefix}#{table} WHERE #{key}=#{id}").last_insert_id
end

smf = engine.start_with?("smf")
phpbb = engine.start_with?("phpbb")
post_table, post_key, post_topic, post_board, post_author, posted, guest_name, body, post_visible,
  topic_table, topic_key, topic_board, topic_visible, member_table, member_key, registered,
  attachment_key, attachment_post, file_identity, download, tables = if smf
    [*%w[messages id_msg id_topic id_board id_member poster_time poster_name body approved topics id_topic id_board approved members id_member date_registered
      id_attach id_msg file_hash downloads], %w[attachments messages topics boards members settings]]
  elsif phpbb
    state = engine == "phpbb30" ? "approved" : "visibility"
    [*%W[posts post_id topic_id forum_id poster_id post_time post_username post_text post_#{state} topics topic_id forum_id topic_#{state}
      users user_id user_regdate attach_id post_msg_id physical_filename download_count], %w[attachments posts topics forums users config]]
  else
    [*%w[posts pid tid fid uid dateline username message visible threads tid fid visible users uid regdate aid pid attachname downloads],
      %w[attachments posts threads forums users settings]]
  end
created = []
begin
  tables.each do |table|
    db.query("CREATE TABLE {prefix}#{table} LIKE #{template}#{table}")
    created << table
    db.query("ALTER TABLE {prefix}#{table} ENGINE=InnoDB")
    db.query("INSERT INTO {prefix}#{table} SELECT * FROM #{template}#{table}")
  end
  db = BoardTransfer::Database.new(connection, prefix)
  identity = BoardMove::NativeImageIdentity.new(db, engine)
  image_condition = smf ? "id_msg>0 AND mime_type='image/jpeg' AND attachment_type=0" : phpbb ? "mimetype='image/jpeg' AND in_message=0" : "filetype='image/jpeg' AND pid>0"
  images = db.query("SELECT #{attachment_key},#{attachment_post} FROM {prefix}attachments WHERE #{image_condition} ORDER BY #{attachment_key}").rows
  avatars = if smf
    db.query("SELECT id_member FROM {prefix}attachments WHERE id_msg=0 AND id_member>0 ORDER BY id_member").rows.flatten
  else
    column = phpbb ? "user_avatar" : "avatar"
    db.query("SELECT #{member_key} FROM {prefix}#{member_table} WHERE #{column}<>'' ORDER BY #{member_key}").rows.flatten
  end
  check(images.size == 2 && avatars.size == 2, "Expected two synthetic photos and avatars")
  photo = ->(id, post) { identity.fingerprint(kind: "image", id: id, owner: post) }
  avatar = ->(id) { identity.fingerprint(kind: "avatar", id: id, owner: id) }
  baseline = -> { [images.map { |id, post| photo.call(id, post) }, avatars.map { |id| avatar.call(id) }] }
  initial = baseline.call
  check(initial.flatten.all? { |digest| digest.is_a?(String) && /\A[0-9a-f]{64}\z/.match?(digest) } && initial.flatten.uniq.size == 4,
    "Native photo/avatar identity missing or ambiguous")
  authors = images.to_h do |id, post|
    [id, db.query("SELECT #{post_author} FROM {prefix}#{post_table} WHERE #{post_key}=#{post}").rows.dig(0, 0)]
  end
  guest = phpbb ? 1 : 0
  guest_id, guest_post = images.find { |id, _| authors[id] == guest }
  image, post = images.find { |id, _| authors[id] != guest }
  check(guest_id && image, "Expected registered and guest native authors")
  author = authors.fetch(image)
  member = avatars.first
  other_avatar = avatars.last
  prior_image = photo.call(image, post)
  prior_guest = photo.call(guest_id, guest_post)
  prior_avatar = avatar.call(member)
  read_baseline = db.snapshot do
    reader = BoardMove::NativeImageIdentity.new(db, engine, mode: :read)
    [images.map { |id, owner| reader.fingerprint(kind: "image", id: id, owner: owner) },
      avatars.map { |id| reader.fingerprint(kind: "avatar", id: id, owner: id) }]
  end
  check(read_baseline == initial, "Grouped read-snapshot identity differed from live checks")
  db.snapshot(write: true, commit: false) do
    scenario = lambda do |&block|
      db.query("SAVEPOINT native_image_change")
      begin
        block.call
      ensure
        db.query("ROLLBACK TO SAVEPOINT native_image_change")
        db.query("RELEASE SAVEPOINT native_image_change")
      end
      check(baseline.call == initial, "Rollback did not restore native identities")
    end
    label = phpbb ? "real_filename" : "filename"
    lookup = ->(type, id, owner) { identity.file_fingerprint(kind: type, id: id, post: owner) }
    details = lookup.call("image", image, post)
    check(details && lookup.call("attachment", image, post).nil?, "Photo was mistaken for a document")
    scenario.call do
      db.update("attachments", attachment_key, image, label => "Changed.jpg")
      check(lookup.call("image", image, post) != details, "A new label recovered superseded file details")
      check(photo.call(image, post) == prior_image, "A label change altered the original photo identity")
    end
    if ENV["CHECK_FILE_DETAILS"] == "yes"
      document = db.query("SELECT #{attachment_key} FROM {prefix}attachments WHERE #{label}='Field notes.zip'").rows
      check(document.one?, "Need one synthetic ZIP")
      file = document.first.first
      lookup_document = -> { lookup.call("attachment", file, post) }
      binding = lookup_document.call
      check(binding && binding != details && lookup.call("image", file, post).nil?, "Document identity missing or misclassified")
      check(lookup.call("attachment", file, guest_post).nil?, "Wrong document owner matched")
      scenario.call do
        db.update("attachments", attachment_key, file, download => 18)
        check(lookup_document.call == binding, "A download invalidated the original file details")
      end
      scenario.call do
        db.update("attachments", attachment_key, file, label => "New name.zip")
        check(lookup_document.call != binding, "Rename retained a document binding")
      end
      scenario.call do
        db.update("attachments", attachment_key, file, attachment_post => guest_post)
        check(lookup_document.call.nil?, "Reassignment retained a document binding")
      end
      scenario.call do
        db.update(post_table, post_key, post, post_author => guest)
        check(lookup_document.call != binding, "Changed author retained a document binding")
      end
      if phpbb
        scenario.call do
          db.update("attachments", attachment_key, file, attach_comment: "New caption")
          check(lookup_document.call != binding, "Edited comment retained a document binding")
        end
      end
    end

    check(photo.call(image, guest_post).nil? && identity.fingerprint(kind: "avatar", id: member, owner: other_avatar).nil?, "Wrong post or avatar owner matched")
    check(photo.call(9_000_000, post).nil? && avatar.call(9_000_000).nil?, "Missing native ID matched")

    scenario.call do
      db.query("UPDATE {prefix}#{post_table} SET #{posted}=#{posted}+1 WHERE #{post_key}=#{post}")
      check(photo.call(image, post) != prior_image && photo.call(guest_id, guest_post) == prior_guest, "A changed creation time matched the old post or altered unrelated identity")
    end
    scenario.call do
      db.update(post_table, post_key, guest_post, guest_name => "Changed guest attribution")
      check(photo.call(guest_id, guest_post) != prior_guest && photo.call(image, post) == prior_image, "Guest attribution was not bound independently")
    end
    scenario.call do
      db.update(post_table, post_key, post, post_author => guest)
      check(photo.call(image, post) != prior_image, "Reassigned native post author matched original")
    end
    scenario.call do
      db.query("UPDATE {prefix}#{member_table} SET #{registered}=#{registered}+1 WHERE #{member_key}=#{author}")
      check(photo.call(image, post) != prior_image && photo.call(guest_id, guest_post) == prior_guest, "Registered author identity change was not detected")
    end
    scenario.call do
      db.query("UPDATE {prefix}#{member_table} SET #{registered}=#{registered}+1 WHERE #{member_key}=#{member}")
      check(avatar.call(member) != prior_avatar && avatar.call(other_avatar) == initial.last.last, "Avatar survived replaced account identity or unrelated owner changed")
    end
    scenario.call do
      db.update(post_table, post_key, post, body => "Native body edit or fixed inline markers")
      db.query("UPDATE {prefix}attachments SET #{download}=#{download}+1 WHERE #{attachment_key}=#{image}")
      check(photo.call(image, post) == prior_image, "Volatile body/counter edits invalidated upload identity")
    end
    scenario.call do
      other = db.query(<<~SQL).rows.first
        SELECT #{topic_key},#{topic_board} FROM {prefix}#{topic_table}
        WHERE #{topic_key}<>(SELECT #{post_topic} FROM {prefix}#{post_table} WHERE #{post_key}=#{post}) AND #{topic_visible}=1 LIMIT 1
      SQL
      check(other, "Need a second retained native topic")
      db.update(post_table, post_key, post, post_topic => other[0], post_board => other[1])
      check(photo.call(image, post) == prior_image, "Retained same-post topic/board move invalidated physical upload")
      if phpbb
        db.update("attachments", attachment_key, image, topic_id: other[0])
        check(photo.call(image, post) == prior_image, "Native phpBB moved attachment topic ID changed upload identity")
      end
    end
    scenario.call do
      db.update(post_table, post_key, post, post_visible => 0)
      check(photo.call(image, post).nil?, "Unapproved or removed post retained original binding")
    end
    scenario.call do
      topic = db.query("SELECT #{post_topic} FROM {prefix}#{post_table} WHERE #{post_key}=#{post}").rows.dig(0, 0)
      db.update(topic_table, topic_key, topic, topic_visible => 0)
      check(photo.call(image, post).nil?, "Unapproved or removed topic retained original binding")
    end
    scenario.call do
      if smf
        db.update("attachments", attachment_key, image, approved: 0)
      elsif phpbb
        db.update("attachments", attachment_key, image, is_orphan: 1)
      else
        db.update("attachments", attachment_key, image, visible: 0)
      end
      check(photo.call(image, post).nil?, "Unapproved or orphaned image retained original binding")
    end
    scenario.call do
      changed = smf ? "b" * 40 : phpbb ? "#{author}_#{'b' * 32}" : "post_#{author}_#{'b' * 32}.attach"
      db.update("attachments", attachment_key, image, file_identity => changed)
      check(photo.call(image, post) != prior_image, "Changed physical file name or hash retained binding")
    end
    scenario.call do
      db.update("attachments", attachment_key, image, attachment_post => guest_post)
      check(photo.call(image, post).nil?, "Moved attachment kept previous post binding")
    end
    scenario.call do
      db.query("DELETE FROM {prefix}attachments WHERE #{attachment_key}=#{image}")
      check(photo.call(image, post).nil?, "Deleted native upload retained binding")
    end
    scenario.call do
      db.query("DELETE FROM {prefix}#{post_table} WHERE #{post_key}=#{post}")
      check(photo.call(image, post).nil?, "Missing native post retained upload binding")
    end
    unless smf
      scenario.call do
        duplicate = duplicate_row(db, "attachments", attachment_key, image)
        db.update("attachments", attachment_key, duplicate, (phpbb ? "is_orphan" : "visible") => (phpbb ? 1 : 0))
        check(photo.call(image, post).nil?, "Ambiguous generated physical upload was accepted")
      end
    end
    if smf
      scenario.call do
        board = db.query("SELECT id_board FROM {prefix}messages WHERE id_msg=#{post}").rows.dig(0, 0)
        db.query("INSERT INTO {prefix}settings (variable,value) VALUES ('recycle_enable','1'),('recycle_board','#{board}') ON DUPLICATE KEY UPDATE value=VALUES(value)")
        check(photo.call(image, post).nil?, "Native recycled post retained original binding")
      end
      avatar_attachment = db.query("SELECT id_attach FROM {prefix}attachments WHERE id_msg=0 AND id_member=#{member}").rows.dig(0, 0)
      scenario.call do
        db.update("attachments", "id_attach", avatar_attachment, file_hash: "d" * 40)
        check(avatar.call(member) != prior_avatar, "Changed avatar upload hash retained binding")
      end
      scenario.call do
        db.update("members", "id_member", member, avatar: "Competing avatar.jpg")
        check(avatar.call(member).nil?, "Competing gallery avatar accepted")
      end
      scenario.call do
        duplicate_row(db, "attachments", "id_attach", avatar_attachment)
        check(avatar.call(member).nil?, "Ambiguous SMF avatar attachments accepted")
      end
      scenario.call do
        db.query("DELETE FROM {prefix}attachments WHERE id_attach=#{avatar_attachment}")
        check(avatar.call(member).nil?, "Deleted SMF avatar retained binding")
      end
    else
      column = phpbb ? "user_avatar" : "avatar"
      type_column = phpbb ? "user_avatar_type" : "avatartype"
      slot = db.query("SELECT #{column} FROM {prefix}users WHERE #{member_key}=#{member}").rows.dig(0, 0)
      scenario.call do
        changed = phpbb ? "#{member}_1.jpg" : slot.sub(/[a-f0-9]{16}\.jpg\z/, "#{'d' * 16}.jpg")
        db.update("users", member_key, member, column => changed)
        check(avatar.call(member) != prior_avatar, "Replaced avatar upload slot retained binding")
      end
      scenario.call do
        type = db.query("SELECT #{type_column} FROM {prefix}users WHERE #{member_key}=#{member}").rows.dig(0, 0)
        db.update("users", member_key, other_avatar, column => slot, type_column => type)
        check(avatar.call(member).nil?, "Another member's competing avatar slot accepted")
      end
      scenario.call do
        db.update("users", member_key, member, column => "")
        check(avatar.call(member).nil?, "Deleted uploaded avatar retained binding")
      end
      if phpbb
        scenario.call do
          db.query("UPDATE {prefix}config SET config_value='changed_salt' WHERE config_name='avatar_salt'")
          check(avatar.call(member) != prior_avatar, "Changed native phpBB avatar physical slot was not verified")
        end
      else
        scenario.call do
          db.query("UPDATE {prefix}settings SET value='uploads/changed' WHERE name='avataruploadpath'")
          check(avatar.call(member).nil?, "Changed MyBB avatar storage accepted old slot")
        end
      end
    end
  end
  check(baseline.call == initial, "Transaction rollback did not restore synthetic identities")

  # In the append-only writer, the first lookup indexes existing physical
  # names and later lookups scan only newly assigned IDs. A freshly added
  # independent slot is accepted, but a newly appended collision invalidates
  # the previous slot even if the second attachment is invisible.
  db.snapshot(write: true, commit: false) do
    writer = BoardMove::NativeImageIdentity.new(db, engine, mode: :write)
    check(writer.fingerprint(kind: "image", id: image, owner: post) == prior_image &&
      writer.fingerprint(kind: "avatar", id: member, owner: member) == prior_avatar, "Writer index disagreed with native identity")
    new_image = duplicate_row(db, "attachments", attachment_key, image)
    fresh_name = smf ? "e" * 40 : phpbb ? "#{author}_#{'e' * 32}" : "post_#{author}_#{'e' * 32}.attach"
    db.update("attachments", attachment_key, new_image, file_identity => fresh_name)
    check(writer.fingerprint(kind: "image", id: new_image, owner: post) == photo.call(new_image, post) &&
      photo.call(new_image, post), "New appended upload slot was not incrementally indexed")
    check(writer.fingerprint(kind: "image", id: image, owner: post) == prior_image, "Unrelated appended upload changed existing slot")
    if smf
      first_avatar = db.query("SELECT id_attach,attachment_type FROM {prefix}attachments WHERE id_msg=0 AND id_member=#{member}").rows.first
      if first_avatar.last == 1
        duplicate = duplicate_row(db, "attachments", "id_attach", first_avatar.first)
        db.update("attachments", "id_attach", duplicate, id_member: other_avatar)
        check(writer.fingerprint(kind: "avatar", id: member, owner: member).nil?, "Incremental custom-avatar index missed an appended collision")
        reader = BoardMove::NativeImageIdentity.new(db, engine, mode: :read)
        check(reader.fingerprint(kind: "avatar", id: member, owner: member).nil?, "Grouped native avatar scan missed a duplicate slot")
      end
    else
      duplicate = duplicate_row(db, "attachments", attachment_key, image)
      db.update("attachments", attachment_key, duplicate, (phpbb ? "is_orphan" : "visible") => (phpbb ? 1 : 0))
      check(writer.fingerprint(kind: "image", id: image, owner: post).nil?, "Incremental upload index missed appended duplicate")
      reader = BoardMove::NativeImageIdentity.new(db, engine, mode: :read)
      check(reader.fingerprint(kind: "image", id: image, owner: post).nil?, "Grouped read snapshot missed duplicate native slot")
      check(reader.fingerprint(kind: "image", id: new_image, owner: post) == photo.call(new_image, post),
        "Grouped read snapshot lost unrelated new image")
    end
  end
  check(baseline.call == initial, "Append-only collision test left native changes")

  unless smf
    db.snapshot(write: true, commit: false) do
      writer = BoardMove::NativeImageIdentity.new(db, engine, mode: :write)
      check(writer.fingerprint(kind: "avatar", id: member, owner: member) == prior_avatar, "Initial avatar upload index wrong")
      column = phpbb ? "user_avatar" : "avatar"
      type_column = phpbb ? "user_avatar_type" : "avatartype"
      blank = db.query("SELECT #{member_key} FROM {prefix}users WHERE #{member_key}>#{guest} AND #{column}='' LIMIT 1").rows.dig(0, 0)
      check(blank, "Need a synthetic account with no avatar")
      slot, type = if phpbb
        ["#{blank}_1700000000.jpg", engine == "phpbb30" ? 1 : "avatar.driver.upload"]
      else
        directory = db.query("SELECT value FROM {prefix}settings WHERE name='avataruploadpath'").rows.dig(0, 0)
        ["#{directory.sub(%r{/+$}, '')}/avatar_#{blank}_#{'a' * 16}.jpg", "upload"]
      end
      db.update("users", member_key, blank, column => slot, type_column => type)
      fresh = writer.fingerprint(kind: "avatar", id: blank, owner: blank)
      check(fresh && fresh == avatar.call(blank) && writer.fingerprint(kind: "avatar", id: member, owner: member) == prior_avatar,
        "Index failed to include a newly assigned native avatar without rescanning all users")
    end
  end
  check(baseline.call == initial, "Avatar index test changed synthetic initial identities")
  puts "#{engine}: native image/avatar slots, guest and member attribution, stable post moves, approvals, physical changes, grouped read and incremental write checks, ambiguity, removal and rollback passed"
ensure
  db.query("DROP TABLE #{created.map { |table| "{prefix}#{table}" }.join(',')}") if created.any?
  connection.close
end
