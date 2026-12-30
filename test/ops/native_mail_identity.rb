#!/usr/bin/env ruby
# Use a synthetic forum_move profile fixture containing Author, Host,
# Reader and Peer. Clone only the native schemas and selected synthetic
# accounts into a fresh PREFIX. All mail writes and edits roll back.
# DISPOSABLE_TEST=yes PREFIX=rb_identity_smf_ TEMPLATE_PREFIX=qa208smf_ \
#   ruby test/ops/native_mail_identity.rb smf21
require "trilogy"
require "set"
require "cgi"
require_relative "../../lib/board_transfer"
require_relative "../../lib/board_transfer/database"
require_relative "../../lib/board_transfer/source"
require_relative "../../lib/board_move"
require_relative "../../lib/board_move/native_mail_identity"

abort "Choose a disposable synthetic native mail fixture" unless ENV["DISPOSABLE_TEST"] == "yes" && ARGV.size == 1 && BoardMove::ENGINES.include?(ARGV.first)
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

smf = engine.start_with?("smf")
mybb = engine == "mybb18"
phpbb = engine.start_with?("phpbb")
member_table, member_key, name_col, stamp_col, message_table, message_key, body_col, subject_col, tables = if smf
  ["members", "id_member", "member_name", "date_registered", "personal_messages", "id_pm", "body", "subject",
    %w[members personal_messages pm_recipients] + (engine == "smf21" ? %w[pm_labels pm_labeled_messages] : [])]
elsif mybb
  ["users", "uid", "username", "regdate", "privatemessages", "pmid", "message", "subject", %w[users privatemessages]]
else
  ["users", "user_id", "username", "user_regdate", "privmsgs", "msg_id", "message_text", "message_subject",
    %w[users privmsgs privmsgs_to privmsgs_folder groups config]]
end
created = []
begin
  tables.each do |table|
    db.query("CREATE TABLE {prefix}#{table} LIKE #{template}#{table}")
    created << table
    db.query("ALTER TABLE {prefix}#{table} ENGINE=InnoDB")
  end
  db.query("INSERT INTO {prefix}#{member_table} SELECT * FROM #{template}#{member_table} WHERE #{name_col} IN ('Author','Host','Reader','Peer')")
  if phpbb
    db.query("INSERT INTO {prefix}groups SELECT * FROM #{template}groups WHERE group_name LIKE '%Film Club%'")
    db.query("INSERT INTO {prefix}config SELECT * FROM #{template}config WHERE config_name='pm_max_boxes'")
  end
  db = BoardTransfer::Database.new(connection, prefix)
  ids = db.query("SELECT #{name_col},#{member_key} FROM {prefix}#{member_table}").rows.to_h
  sender, host, reader, peer = %w[Author Host Reader Peer].map { |name| ids.fetch(name) }
  members = ids.values.to_set
  adapter = BoardMove::MailItem.adapter(db, engine)
  binding_adapter = BoardMove::NativeMailIdentity.new(db, engine)
  source = BoardTransfer::Source.new(db, engine)
  issue = ->(*) {}
  stamp = Time.now.to_i - 60
  delivery = ->(member, blind: false, kept: true, read: false) { { "member" => member, "blind" => blind, "kept" => kept, "read" => read } }
  original = { "type" => "mail_item", "id" => 71, "sender" => sender, "sent" => true, "time" => stamp,
    "body" => "Café & film\n[b]literal[/b] <b>safe</b> https://example.invalid/a", "subject" => "Binding café & film",
    "recipients" => [delivery.call(host, read: true), delivery.call(reader, blind: true), delivery.call(peer, kept: false)] }
  write = lambda do |mail|
    yields = []
    subject = mybb ? mail["subject"] : CGI.escapeHTML(mail["subject"])
    check(adapter.write(mail, subject: subject, issue: issue) { |id, member| yields << [id, member] }, "Synthetic native mail write declined")
    native_ids = mybb ? adapter.written_ids : yields.map(&:first)
    binding = binding_adapter.capture(mail, ids: native_ids)
    check(binding && binding["ids"] == native_ids.sort && binding["sender"] == sender, "Cannot bind actual native mail")
    check(BoardMove::NativeMailIdentity.validate!(JSON.parse(JSON.generate(binding))) == binding, "Binding is not native JSON")
    [binding, native_ids, yields]
  end
  read = lambda do |allowed = members|
    output = []
    adapter.read(members: allowed, decode: source.method(:decode), plain: source.method(:plain_text), issue: issue) do |row|
      output << [row, mybb ? adapter.current_ids.dup : [row.fetch("id")]]
    end
    check(adapter.current_ids.nil?, "MyBB current IDs escaped their yield") if mybb
    output
  end
  match = ->(binding, row, native_ids) { binding_adapter.matches?(binding, row, ids: native_ids) }
  return_letter = ->(subject, allowed = members) { read.call(allowed).find { |row, _| row["subject"] == subject } }
  db.snapshot(write: true, commit: false) do
    binding, native_ids, yields = write.call(original)
    row, emitted_ids = return_letter.call(original["subject"])
    check(match.call(binding, row, emitted_ids), "Unchanged native mail did not match")
    check(!match.call(binding, row.merge("body" => "Changed portable body"), emitted_ids), "Non-native portable body matched")
    check(!match.call(binding, row.merge("sender" => peer), emitted_ids), "Different portable sender matched")
    check(return_letter.call(original["subject"], members - [sender]).nil?, "Excluded sender yielded a recoverable letter")
    unavailable = return_letter.call(original["subject"], members - [peer])
    check(!unavailable || !match.call(binding, *unavailable), "Excluded historical addressee yielded a recoverable file")
    check(binding_adapter.capture(original.merge("body" => "Unrelated portable body"), ids: native_ids).nil?, "Capture bound unrelated native body")
    id = native_ids.first
    host_id = mybb ? yields.find { |_, member| member == host }.first : id
    reader_id = mybb ? yields.find { |_, member| member == reader }.first : id

    changed = lambda do |&block|
      db.query("SAVEPOINT native_mail_identity_change")
      begin
        block.call
      ensure
        db.query("ROLLBACK TO SAVEPOINT native_mail_identity_change")
        db.query("RELEASE SAVEPOINT native_mail_identity_change")
      end
      check(match.call(binding, *return_letter.call(original["subject"])), "Rollback did not restore binding")
    end
    changed.call do
      if smf
        db.query("UPDATE {prefix}pm_recipients SET is_read=3 WHERE id_pm=#{id} AND id_member=#{reader}")
      elsif mybb
        db.update(message_table, message_key, reader_id, status: 1)
        db.update(message_table, message_key, host_id, folder: 5)
      else
        db.query("UPDATE {prefix}privmsgs_to SET pm_unread=0 WHERE msg_id=#{id} AND user_id=#{reader}")
        folder = db.insert("privmsgs_folder", user_id: host, folder_name: "Private folder", pm_count: 1)
        db.query("UPDATE {prefix}privmsgs_to SET folder_id=#{folder} WHERE msg_id=#{id} AND user_id=#{host}")
      end
      check(match.call(binding, *return_letter.call(original["subject"])), "Read state or folder move broke stable binding")
    end
    changed.call do
      if smf
        db.query("UPDATE {prefix}pm_recipients SET deleted=1 WHERE id_pm=#{id} AND id_member=#{host}")
      elsif mybb
        db.update(message_table, message_key, host_id, folder: 4)
      else
        db.query("DELETE FROM {prefix}privmsgs_to WHERE msg_id=#{id} AND user_id=#{host}")
      end
      smaller = return_letter.call(original["subject"])
      check(smaller && !smaller.first["recipients"].find { |copy| copy["member"] == host }&.fetch("kept") &&
        match.call(binding, *smaller), "Deleting an original retained copy did not shrink its audience safely")
    end
    changed.call do
      if smf
        db.update(message_table, message_key, id, deleted_by_sender: 1)
        db.query("DELETE FROM {prefix}pm_recipients WHERE id_pm=#{id} AND id_member=#{reader}")
      elsif mybb
        db.query("DELETE FROM {prefix}privatemessages WHERE pmid IN (#{id},#{reader_id})")
      else
        db.query("DELETE FROM {prefix}privmsgs_to WHERE msg_id=#{id} AND user_id IN (#{sender},#{reader})")
      end
      smaller = return_letter.call(original["subject"])
      check(smaller && !smaller.first["sent"] && match.call(binding, *smaller), "Physical sender and BCC deletion broke safe remaining audience")
    end
    [sender, peer].each do |member|
      changed.call do
        db.query("UPDATE {prefix}#{member_table} SET #{stamp_col}=#{stamp_col}+1 WHERE #{member_key}=#{member}")
        check(!match.call(binding, *return_letter.call(original["subject"])), "Replaced sender or historical deleted recipient matched")
      end
    end
    changed.call do
      if smf
        db.query("UPDATE {prefix}pm_recipients SET deleted=0 WHERE id_pm=#{id} AND id_member=#{peer}")
      elsif mybb
        db.query(<<~SQL)
          INSERT INTO {prefix}privatemessages (uid,toid,fromid,folder,subject,message,dateline,status,recipients,smilieoff,includesig,receipt)
          SELECT #{peer},#{peer},fromid,1,subject,message,dateline,0,recipients,smilieoff,includesig,receipt
          FROM {prefix}privatemessages WHERE pmid=#{host_id}
        SQL
      else
        db.insert("privmsgs_to", msg_id: id, author_id: sender, user_id: peer, folder_id: 0, pm_deleted: 0, pm_unread: 0, pm_new: 0)
      end
      check(!match.call(binding, *return_letter.call(original["subject"])), "Newly retained historical address widened file audience")
    end
    [body_col, subject_col].each do |column|
      changed.call do
        db.update(message_table, message_key, id, column => "Reused message identity")
        check(!read.call.any? { |current, ids_now| match.call(binding, current, ids_now) }, "Changed native #{column} or split copy inherited a file binding")
      end
    end
    changed.call do
      if smf
        db.query("UPDATE {prefix}pm_recipients SET bcc=0 WHERE id_pm=#{id} AND id_member=#{reader}")
      elsif mybb
        db.query(<<~SQL)
          UPDATE {prefix}privatemessages a JOIN {prefix}privatemessages b ON b.pmid=#{host_id}
          SET a.recipients=b.recipients WHERE a.pmid=#{id}
        SQL
      else
        db.update(message_table, message_key, id, bcc_address: "u_#{peer}")
      end
      check(!read.call.any? { |current, ids_now| match.call(binding, current, ids_now) }, "Changed native address header matched")
    end

    if mybb
      changed.call do
        db.query(<<~SQL)
          INSERT INTO {prefix}privatemessages (uid,toid,fromid,folder,subject,message,dateline,status,recipients,smilieoff,includesig,receipt)
          SELECT uid,toid,fromid,folder,subject,message,dateline,status,recipients,smilieoff,includesig,receipt
          FROM {prefix}privatemessages WHERE pmid=#{host_id}
        SQL
        copies = read.call.select { |current, _| current["subject"] == original["subject"] }
        check(copies.size > 1 && copies.none? { |current, ids_now| match.call(binding, current, ids_now) }, "Split duplicate MyBB send inherited the binding")
      end
    end

    sent_only = original.merge("id" => 72, "subject" => "Sent-only fixture", "time" => stamp + 1,
      "recipients" => [delivery.call(peer, kept: false)])
    sent_binding, sent_ids, sent_yields = write.call(sent_only)
    check(sent_ids.one? && (!mybb || sent_yields.empty?), "MyBB sent-only write did not expose its original native row")
    check(match.call(sent_binding, *return_letter.call(sent_only["subject"])), "Sent-only native letter failed binding")
    if mybb
      self_mail = original.merge("id" => 73, "subject" => "Self mail", "time" => stamp + 2, "recipients" => [delivery.call(sender, read: true)])
      self_binding, self_ids, = write.call(self_mail)
      check(self_ids.size == 2 && match.call(self_binding, *return_letter.call(self_mail["subject"])), "Distinct native sender and self-recipient copies failed binding")
      changed.call do
        db.update(message_table, message_key, self_ids.first, folder: 1)
        db.update(message_table, message_key, self_ids.last, folder: 2)
        check(!match.call(self_binding, *return_letter.call(self_mail["subject"])), "Swapped MyBB self-addressed roles matched original IDs")
      end
      largest = binding.merge("ids" => (1..4097).to_a, "sender" => 4_294_967_295,
        "recipients" => (4_294_963_199...4_294_967_295).map { |member| [member, 1] })
      check(BoardMove::NativeMailIdentity.validate!(largest) == largest && JSON.generate(largest).bytesize < 180 * 1024,
        "Binding exceeds size budget for 4096 recipients")
    end
    if phpbb
      group = db.query("SELECT group_id FROM {prefix}groups ORDER BY group_id LIMIT 1").rows.dig(0, 0)
      check(group, "Synthetic native group missing")
      group_mail = original.merge("id" => 74, "subject" => "Group fixture", "time" => stamp + 3,
        "groups" => [{ "id" => group, "blind" => true }], "recipients" => [delivery.call(host), delivery.call(reader, blind: true).merge("via_group" => true)])
      group_binding, group_ids, = write.call(group_mail)
      check(match.call(group_binding, *return_letter.call(group_mail["subject"])), "Live native group header failed binding")
      changed.call do
        db.query("DELETE FROM {prefix}privmsgs_to WHERE msg_id=#{group_ids.first} AND user_id=#{reader}")
        check(match.call(group_binding, *return_letter.call(group_mail["subject"])), "Deleted group recipient failed smaller audience check")
      end
      changed.call do
        db.update("groups", "group_id", group, group_name: "Replaced group")
        check(!match.call(group_binding, *return_letter.call(group_mail["subject"])), "Replaced native group matched an older header")
      end
    end
    malformed = binding.merge("ids" => [binding["ids"].first] * 2)
    begin
      BoardMove::NativeMailIdentity.validate!(malformed)
      raise "Duplicate binding IDs accepted"
    rescue BoardMove::Invalid
    end
    check(!match.call(malformed, row, emitted_ids), "Malformed binding matched live mail")
  end
  check(db.query("SELECT COUNT(*) FROM {prefix}#{message_table}").rows == [[0]], "Rollback left native PM rows")
  puts "#{engine}: exact native body/address/owner binding, read/folder changes, partial deletion, widened audience, identity reuse, sent-only copies and rollback passed"
ensure
  db.query("DROP TABLE #{created.map { |table| "{prefix}#{table}" }.join(',')}") if created.any?
  connection.close
end
