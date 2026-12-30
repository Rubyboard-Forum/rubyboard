#!/usr/bin/env ruby
# Full private move regression. Run only on a fresh disposable native forum
# database with media settings and empty writable native media directories.
require "tmpdir"
require_relative "mail_fixture"
require_relative "account_fields_fixture"
require_relative "file_download_fixture"
require_relative "post_control_fixture"
require_relative "post_render_fixture"
require_relative "forum_rule_fixture"
require_relative "help_fixture"
require_relative "calendar_fixture"
require_relative "activity_fixture"
require_relative "reason_fixture"
require_relative "notice_fixture"
require_relative "smiley_fixture"
require_relative "inbox_record_fixture"
require "open3"
require "stringio"
require_relative "../../lib/board_transfer"
require_relative "../../lib/board_move"
require_relative "../../lib/board_move/package"
require_relative "../../app/models/board_image"

abort "Set DISPOSABLE_TEST=yes for a test database" unless ENV["DISPOSABLE_TEST"] == "yes"
engine = ARGV.fetch(0)
abort "Unknown native profile" unless BoardMove::ENGINES.include?(engine)
root = Pathname.new(ENV.fetch("MEDIA_ROOT"))
abort "Set an absolute media root" unless root.absolute? && root.directory? && root.realpath == root


def bridge(engine, action, file, apply: nil, rejection: nil, restore: ENV["RESTORE_PROFILE_FIELDS"],
           access: ENV["PRESERVE_ACCESS"], rules: ENV["RESTORE_FORUM_RULES"], drafts: ENV["PRESERVE_DRAFTS"], restore_site: ENV["RESTORE_SITE_SETTINGS"], group_mail: ENV["PRESERVE_GROUP_MAIL"],
           post_files: ENV["PRESERVE_POST_FILES"], mail_files: ENV["PRESERVE_MAIL_FILES"], originals: ENV["PRESERVE_IMAGE_ORIGINALS"])
  command = File.expand_path("../../bin/forum-move", __dir__)
  env = { "OFFLINE_COPY" => "yes", "APPLY" => apply, "RESTORE_PROFILE_FIELDS" => restore }
  env["RESTORE_SITE_SETTINGS"] = restore_site
  env["PRESERVE_ACCESS"] = access
  env["PRESERVE_DRAFTS"] = drafts
  env["RESTORE_FORUM_RULES"] = rules
  env["PRESERVE_GROUP_MAIL"] = group_mail
  env["PRESERVE_POST_FILES"] = post_files
  env["PRESERVE_MAIL_FILES"] = mail_files
  env["PRESERVE_IMAGE_ORIGINALS"] = originals
  out, err, status = Open3.capture3(env, command, action, engine, file.to_s)
  if rejection
    raise "Expected #{rejection.inspect}, got #{err}" unless !status.success? && err.include?(rejection)
  else
    raise err unless status.success?
  end
  out
end

if ENV["CHECK_HISTORY"] == "yes"
  key = ENV.fetch("HISTORY_KEY_FILE")
  bridge(engine, "prepare-history", key)
  bridge(engine, "prepare-history", key, rejection: "already exists")
end

Dir.mktmpdir("private-forum-move") do |dir|
  input = Pathname.new(dir).join("input")
  output = Pathname.new(dir).join("output")
  input.mkdir(0o700)
  output.mkdir(0o700)
  stamp = Time.now.to_i - 60
  preserve_images = BoardMove.preserve_image_originals?
  held_files = BoardMove.preserve_post_files?
  check_calendar = ENV["CHECK_CALENDAR"] == "yes"
  check_inbox_records = ENV["CHECK_INBOX_RECORDS"] == "yes"
  check_smileys = ENV["CHECK_SMILEY_CATALOG"] == "yes"
  check_notices = ENV["CHECK_NOTICES"] == "yes"
  check_reasons = ENV["CHECK_REASONS"] == "yes"
  check_activity = ENV["CHECK_ACTIVITY"] == "yes"
  check_help = ENV["CHECK_HELP"] == "yes"
  check_rules = ENV["CHECK_FORUM_RULES"] == "yes"
  draft_archive = BoardMove.preserve_drafts?
  draft_addresses = engine.start_with?("phpbb") && ENV["CHECK_MAIL_DRAFTS"] == "yes" && BoardMove.preserve_drafts?
  hidden_files = ENV["CHECK_HIDDEN_FILES"] == "yes"
  if hidden_files
    raise "Enable protected files and history" unless key && BoardMove.preserve_hidden_files?
    hidden_origin = SecureRandom.hex(16)
    hidden_bytes = Random.new(41).bytes(400_000)
  end
  original_images = {}
  original_avatars = {}
  archive = "PK\x05\x06".b + "\0".b * 18
  legacy_gif = "GIF89a".b + "\x01\0\x01\0\x80\0\0\xff\xff\xff\0\0\0;".b
  damaged_jpeg = "\xff\xd8\xffnot-an-image".b
  if ENV["CHECK_SITE_SETTINGS"] == "yes"
    clock = if %w[phpbb30 mybb18].include?(engine)
      { "offset" => 345, "dst" => 0 }
    else
      { "zone" => "Europe/Madrid", "zone_label" => "Madrid" }
    end
    site = { "name" => "Darkroom & Café", "tagline" => "Old glass & prints",
      "announcement" => "Print exchange on Saturday.", "topics_per_page" => 34, "posts_per_page" => 18 }.merge(clock)
  end
  displays = if ENV["CHECK_DISPLAY"] == "yes"
    {
      1 => { "engine" => "rubyboard", "zone" => "Europe/Madrid", "zone_label" => "Madrid",
        "locale" => "es-ES", "theme" => "midnight", "avatar" => "green" },
      2 => { "engine" => "rubyboard", "offset" => 345, "dst" => 0, "locale" => "en-GB", "theme" => "classic", "avatar" => "blue" },
      5 => { "engine" => "mybb18", "offset" => -210, "dst" => 2, "dst_active" => 1,
        "language" => "english", "locale" => "en", "date_format" => "d-m-Y", "time_format" => "H:i", "theme" => "midnight" },
      6 => { "engine" => "rubyboard", "zone" => "UTC", "locale" => "en", "theme" => "classic", "avatar" => "fox" }
    }
  end
  check_alerts = ENV["CHECK_ALERTS"] == "yes"
  if check_alerts
    raise "Use display and history for alert checks" unless displays && key
    displays[1]["alerts"] = { "engine" => "rubyboard", "rules" => {}, "reply" => false, "new_topic" => true, "mention" => true }
    displays[2]["alerts"] = { "engine" => "rubyboard", "rules" => {}, "reply" => true, "new_topic" => false, "mention" => false }
    rules = case engine
    when "smf20" then { "notify_types" => 1, "pm_email_notify" => 2 }
    when "smf21" then { "msg_mention" => 3, "msg_like" => 1, "topic_notify" => 2 }
    when "mybb18" then { "pmnotify" => 1, "pmnotice" => 2, "subscriptionmethod" => 2 }
    when "phpbb30" then { "user_notify_pm" => 1, "user_notify_type" => 2 }
    else { "quote_board" => 1, "post_email" => 1, "user_allow_massemail" => 1 }
    end
    displays[6]["alerts"] = { "engine" => engine, "rules" => rules }
  end
  protected_mail = ENV["PRESERVE_GROUP_MAIL"] == "yes" && ENV["CHECK_FOLDERS"] == "yes"
  file_return = ENV["PRESERVE_MAIL_FILES"] == "yes" && ENV["CHECK_MAIL_FILES"] == "yes"
  raise "Use the group and protected history fixtures for private file checks" if file_return && !(protected_mail && key)
  placement = ENV["CHECK_INLINE_PHOTOS"] == "yes"
  guest_body = placement ? "Guest post · Café & sea\n{{photo:2}}\nUnder the bridge" : "Guest post"
  citations = ENV["CHECK_QUOTES"] == "yes"
  guest_body += "\n山 [quote=Author]Look at this[/quote]" if citations
  snapshot = ENV["CHECK_ACCESS_SNAPSHOT"] == "yes"
  raise "Use PRESERVE_ACCESS, CHECK_HISTORY and CHECK_FOLDERS for the access check" if snapshot && !(BoardMove.preserve_access? && key && ENV["CHECK_FOLDERS"] == "yes")
  history_links = ENV["CHECK_MAIL_THREADS"] == "yes"
  history_details = ENV["CHECK_MAIL_DETAILS"] == "yes"
  letter_fields = {}
  if history_details
    letter_fields[:details] = { "engine" => "phpbb33", "fields" => { "icon_id" => 3, "message_edit_reason" => "Corrected the café",
      "message_edit_user" => 23, "message_edit_time" => stamp + 2, "message_edit_count" => 1, "bbcode_bitfield" => "QA==",
      "enable_bbcode" => 1, "enable_magic_url" => 0, "enable_smilies" => 0, "enable_sig" => 1, "bbcode_uid" => "ab123cde" } }
  end
  package = BoardMove::Package.new(input)
  package.write("rubyboard") do |writer|
    BoardTransfer.new_file(package.discussions) do |out|
      discussions = BoardTransfer::Writer.new(out, "rubyboard")
      discussions.add("forum", id: 1, name: "Pictures")
      totals = ENV["CHECK_TOPIC_VIEWS"] == "yes" ? { views: 94_217 } : {}
      discussions.add("topic", id: 1, title: "Europe", pinned: false, locked: false, **totals)
      discussions.add("post", id: 1, author: 2, name: "Host", time: stamp, body: "Hi", markup: "plain")
      discussions.add("forum", id: 2, name: "Private")
      discussions.add("topic", id: 2, title: "Café", pinned: true, locked: true)
      discussions.add("post", id: 2, author: 1, name: "Author", time: stamp, body: "Look at this", markup: "markdown")
      discussions.add("post", id: 3, author: 4, name: "Guest on holiday", time: stamp + 1, body: guest_body, markup: "bbcode")
      discussions.add("post", id: 4, author: 1, name: "Author", time: stamp + 2, markup: "plain", **BoardTransfer.post_text(""))
      discussions.finish
    end
    if ENV["CHECK_POST_RENDER"] == "yes"
      PostRenderFixture::SETTINGS.each_with_index { |settings, i| writer.add("post_render", post: i + 1, source: settings) }
    end
    if ENV["CHECK_POST_LIKES"] == "yes"
      writer.add("post_like", post: 1, member: 1, time: stamp + 1)
      writer.add("post_like", post: 2, member: 2, time: 0)
      writer.add("post_like", post: 2, member: 5, time: stamp + 3)
    end
    if ENV["CHECK_POST_CONTROLS"] == "yes"
      PostControlFixture.rows(1, 2, 3, 4).each { |fields| writer.add("post_control", **fields) }
    end
    if ENV["CHECK_OLD_LINKS"] == "yes"
      writer.add("board_pin", topic: 2)
      writer.add("topic_alias", source: "camera", old_id: 723, topic: 2)
      writer.add("post_alias", source: "camera", old_id: 801, post: 2)
      writer.add("forum_alias", source: "camera", old_id: 12, forum: 1)
    end
    writer.add("section", id: 1, name: "Club & <field trips>", position: 1)
    writer.add("branch", id: 1, section: 1, parent: 0, position: 1, description: "Frühling & <Sommer> &#60;", access: "inherit")
    writer.add("branch", id: 2, section: 1, parent: 1, position: 2, description: "", access: "staff")
    [[1, "Author"], [2, "Host"], [5, "Peer"], [6, "Reader"]].each do |id, name|
      original = ENV["CHECK_PRIVATE_SIGNATURE"] == "yes" && id == 1 ? { archived_signature: "[b]Cámara[/b]" } : {}
      original[:original_name] = "Márta López" if id == 1 && ENV["CHECK_MEMBER_EVIDENCE"] == "yes"
      original[:account_fields] = AccountFieldsFixture::RECORDS.fetch(name) if ENV["CHECK_ACCOUNT_FIELDS"] == "yes"
      writer.add("member", id: id, name: name, time: stamp, signature: "", **original, email: "#{name.downcase}@example.invalid", status: "active",
        receive_private_messages: name != "Reader")
    end
    if ENV["CHECK_PRIVATE_PREFERENCES"] == "yes"
      writer.add("saved_search", member: 2, forum: 1, name: "Club negatives", author_id: 1,
        filters: { "q" => "Darkroom prints", "author" => "Author" })
      writer.add("saved_search", member: 2, forum: 0, name: "Olympus", filters: { "q" => "Zuiko" })
      writer.add("preference", kind: "archive", member: 2, peer: 5)
      writer.add("preference", kind: "quiet", member: 2, peer: 5)
      writer.add("preference", kind: "mute", member: 5, forum: 1)
      writer.add("preference", kind: "block", member: 6, peer: 5) if engine.start_with?("phpbb")
      writer.add("preference", kind: "ignore", member: 6, peer: 5) if engine.start_with?("smf")
      writer.add("profile", engine: engine.start_with?("phpbb") ? "mybb18" : "phpbb33",
        field: "clubfield", label: "Member reference", value: "Former club 2789", member: 2,
        personal: true, fingerprint: "a" * 64)
    end
    if ENV["CHECK_READ_MARKS"] == "yes"
      writer.add("preference", kind: "read", member: 2, topic: 2, post: 2, time: stamp)
    end
    if ENV["CHECK_INBOX"] == "yes"
      writer.add("preference", kind: "ignore", member: 1, peer: 5) unless engine.start_with?("smf")
      writer.add("preference", kind: "block", member: 1, peer: 5) unless engine.start_with?("phpbb")
    end
    if ENV["CHECK_CONTACTS"] == "yes"
      writer.add("contact", member: 1, peer: 2, added: stamp - 20)
      writer.add("contact", member: 2, peer: 6, added: stamp - 10)
      writer.add("contact", member: 2, peer: 5, added: nil)
    end
    if check_calendar
      CalendarFixture.rows.each { |row| writer.add("calendar_record", **row.except("type")) }
    end
    if check_inbox_records
      InboxRecordFixture.rows.each { |row| writer.add("inbox_record", **row.except("type")) }
    end
    if check_smileys
      SmileyFixture.rows.each { |row| writer.add("smiley_record", **row.except("type")) }
    end
    if check_notices
      NoticeFixture.rows.each { |row| writer.add("notice_record", **row.except("type")) }
    end
    if check_reasons
      ReasonFixture.rows.each { |row| writer.add("reason_record", **row.except("type")) }
    end
    if check_activity
      ActivityFixture.rows.each { |row| writer.add("activity_record", **row.except("type")) }
    end
    if check_help
      HelpFixture.rows.each { |row| writer.add("help_record", **row.except("type")) }
    end
    if check_rules
      ForumRuleFixture.rows(engine).each { |rule| writer.add("forum_rule", **rule) }
    end
    writer.add("site_settings", fields: site, engine: "rubyboard") if site
    displays&.each { |member, settings| writer.add("display", member: member, settings: settings) }
    writer.add("member", id: 3, name: "archive_guest", original_name: "Guest on holiday", time: stamp, signature: "", email: nil, status: "guest")
    writer.add("member", id: 4, name: "guest_post", original_name: "Guest on holiday", time: stamp, signature: "", email: nil, status: "guest")
    writer.add("poll", topic: 2, question: "When?", time: stamp, options: ["Now", "Later"], counts: [0, 2])
    [1, 2].each { |member| writer.add("poll_ballot", topic: 2, member: member, choice: 2) }
    writer.add("edit", post: 2, time: stamp + 5, count: 3, editor: 1, reason: "Public source reason")
    if ENV["CHECK_HISTORY"] == "yes"
      [["moderation", "moderation_events", { "reason" => "Private staff fixture" }],
        ["revision", "post_revisions", { "body" => "Private previous version", "markup" => "plain" }],
        ["report_note", "report_events", { "staff_note" => "Private note fixture" }]].each do |kind, table, data|
        writer.add_history({ "kind" => kind, "table" => table, "data" => data, "id" => 1,
          "time" => stamp + 5, "member" => 1, "actor" => 2, "forum" => 2, "topic" => 2, "post" => 2 })
      end
      if hidden_files
        # The source ID for an old post may also identify a completely different live post.
        parent = BoardMove::HistoryRecord.build({ "kind" => "removed",
          "table" => engine.start_with?("smf") ? "messages" : "posts", "id" => 2,
          "time" => stamp, "post" => 2, "member" => 1, "data" => { "body" => "Withdrawn evidence fixture" } },
          engine: engine, origin: hidden_origin).except("post")
        writer.add_history(parent, preserved: true)
        BoardMove::HiddenFile.each_record(parent: parent, id: 14, name: "Former meeting.txt", bytes: hidden_bytes) do |row|
          writer.add_history(row, preserved: true)
        end
      end
    end
    writer.add("follow", kind: "bookmark", topic: 1, member: 1)
    writer.add("follow", kind: "subscription", topic: 2, member: 2)
    writer.add("preference", kind: "watch", member: 1, forum: 1) if check_alerts
    writer.add("message", id: 1, **letter_fields, sender: 1, recipient: 2, time: stamp, body: "private", subject: "Café & <trip>", read: false)
    known_read = key && ENV["CHECK_FOLDERS"] == "yes"
    timestamp = known_read ? { read_at: stamp + 13 } : {}
    writer.add("message", id: 2, sender: 1, recipient: 2, time: stamp + 1, body: "Long title", subject: "L" * 130, read: true, **timestamp)
    writer.add("message", id: 3, sender: 2, recipient: 1, time: stamp - 20_000_000, body: "Expired", read: true)
    writer.add("message", id: 4, sender: 2, recipient: 1, time: stamp - 20_000_000, body: "Retained", read: true, imported_until: stamp + 86_400)
    writer.add("message", id: 5, sender: 1, recipient: 2, time: stamp + 86_400, body: "Future", read: false)
    # Use separate IDs for the legacy guests. Message numbers can overlap
    # across direct mail and imported envelopes in RubyBoard.
    MailFixture.examples(stamp).each do |item|
      item.fetch("recipients").each { |copy| copy["member"] += 2 if copy["member"] >= 3 }
      item["details"] = { "engine" => "mybb18", "fields" => { "icon" => 5, "smilieoff" => 0, "includesig" => 1 } } if history_details && item["id"] == 2
      item["imported_until"] = stamp + 7_200 if file_return && [1, 2].include?(item["id"])
      if history_details && item["id"] == 4
        item["details"] = { "engine" => "smf20", "fields" => { "from_name" => "Earlier display &amp; spelling" } }
      end
      writer.add("mail_item", **item)
    end
    if history_links
      writer.add("mail_thread", letter_type: "message", letter: 2, root_type: "message", root: 1)
      writer.add("mail_thread", letter_type: "mail_item", letter: 2, root_type: "mail_item", root: 1)
      writer.add("mail_thread", letter_type: "mail_item", letter: 83, root_type: "message", root: 1)
    end
    if ENV["CHECK_POST_DRAFTS"] == "yes"
      FileDownloadFixture.write(writer, "draft_file", "Unpublished\x00\xff".b, id: 401, draft: 1, name: "Original.txt",
        released: true, time: stamp + 10)
      FileDownloadFixture.write(writer, "draft_file", "Held".b, id: 402, draft: 1, name: "Held.txt", released: false, time: stamp + 10)
      FileDownloadFixture.write(writer, "draft_file", "Reply".b, id: 403, draft: 3, name: "Reply.txt", released: true, time: stamp + 10)
      FileDownloadFixture.write(writer, "draft_file", "MZunsafe".b, id: 404, draft: 1, name: "File.txt", released: true, time: stamp + 10)
      ["Darkroom", "Second roll", "Reply"].each_with_index do |subject, i|
        presentation = {}
        if engine == "smf21" && i.zero? && ENV["CHECK_SMF_PRESENTATION"] == "yes"
          presentation[:smf_presentation] = { "smileys_enabled" => 0, "icon" => "thumbup", "locked" => 1, "is_sticky" => 1 }
        end
        writer.add("draft", id: i + 1, member: 2, forum: 1, topic: i == 2 ? 1 : 0, time: stamp + i + 6, **presentation,
          markup: "bbcode", subject: subject, body: "Café & cinema\n[b]Unpublished #{i}[/b]")
      end
    end
    if ENV["CHECK_MAIL_DRAFTS"] == "yes"
      writer.add("mail_draft", id: 700, member: 2, time: stamp + 10, subject: "Not sent",
        body: "Café & cinema\n[b]Thursday[/b]", to: [1], bcc: [6], reply: 1, reply_type: "mail_item",
        **(draft_addresses ? { imported_until: stamp + 7 * 86_400 } : {}))
    end
    if ENV["CHECK_MAIL_FILES"] == "yes"
      FileDownloadFixture.write(writer, "mail_file", "Private notes\x00\xff".b, id: 501, mail: 1, name: "Meeting.txt",
        released: true, comment: "Notes & plans", time: stamp + 1)
      FileDownloadFixture.write(writer, "mail_file", "No sender".b, id: 502, mail: 2, name: "Absent.txt", time: stamp + 2, released: true)
      FileDownloadFixture.write(writer, "mail_file", "Held".b, id: 503, mail: 1, name: "Held.txt", time: stamp + 3, released: false)
      FileDownloadFixture.write(writer, "mail_file", "MZunsafe".b, id: 504, mail: 1, name: "Disguised.txt", time: stamp + 4, released: true)
      FileDownloadFixture.write(writer, "mail_file", "Forbidden".b, id: 505, mail: 1, name: "Policy.pdf", time: stamp + 5, released: true)
    end
    if file_return
      writer.add("mail_item", id: 90, sender: 2, time: stamp + 9, subject: "Single delivery", body: "One recipient",
        sent: true, recipients: [MailFixture.recipient(6)], imported_until: stamp + 7_200)
      FileDownloadFixture.write(writer, "mail_file", "Archive\x00\xff".b * 48_000, id: 506, mail: 83, name: "Group.bin",
        released: true, comment: "For the club", time: stamp + 8)
      FileDownloadFixture.write(writer, "mail_file", "Personal".b, id: 507, mail: 90, name: "Café.txt", time: stamp + 9, released: false)
    end
    if ENV["CHECK_MAIL_FOLDERS"] == "yes"
      writer.add("mail_folder", member: 2, name: "Film")
      writer.add("mail_folder", member: 5, name: "Café & prints")
      writer.add("mail_folder", member: 6, name: "Café & prints")
      writer.add("mail_folder", member: 6, name: "Long folder " + "x" * 80)
    end
    if ENV["CHECK_FOLDERS"] == "yes"
      smf = engine.start_with?("smf")
      phpbb = engine.start_with?("phpbb")
      filing = MailFixture.recipient(2, read: true).merge("inbox" => false, "replied" => true,
        "labels" => smf ? ["Film", "Trips"] : ["Film"])
      if known_read
        filing["read_at"] = stamp + 14
        filing["forwarded"] = true
        filing["forwarded_message"] = true
      end
      extras = smf ? {} : { sent_labels: ["Saved"] }
      if ENV["CHECK_COPY_STATE"] == "yes"
        extras[:sent_state] = { "important" => true, "action" => "replied", "action_at" => stamp + 17 }
        filing["state"] = { "important" => true, "action" => "forwarded", "action_at" => stamp + 15 }
      end
      if snapshot
        writer.add("access_rule", table: "forum_grants", forum: 2, group: 8,
          data: { audience: "group", can_view: true, can_read: true, can_moderate: true })
        writer.add("access_ban", table: "forum_bans", member: 1, forum: 2, active: false,
          starts: stamp - 100, ends: stamp - 1, data: { reason: "Historical club restriction" })
      end
      writer.add("access_group", id: 8, table: "groups", name: "Film Club", data: {})
      [5, 6].each do |member|
        writer.add("access_member", table: "memberships", member: member, group: 8, active: member == 5,
          data: { member_id: member, group_id: 8 })
      end
      if phpbb
        writer.add("mail_item", id: 82, sender: 1, time: stamp + 7, subject: "Contact sheet", body: "The old town",
          sent: true, recipients: [MailFixture.recipient(5)], sent_labels: ["Saved"])
        extras[:groups] = [{ "id" => 8, "blind" => true }]
        filing.merge!("via_group" => true, "blind" => true, "forwarded_message" => true)
      end
      # A retired phpBB group has no live target. Neither SMF nor MyBB can
      # represent even a current named group in a native message header.
      unavailable = phpbb ? { retired: true, name: "Former club", blind: true } : { id: 8, blind: true }
      writer.add("mail_item", id: 83, sender: 1, time: stamp + 8, subject: "Private group", body: "Held message", imported_until: stamp + 7_200,
        sent: true, recipients: [MailFixture.recipient(6, blind: true).merge("via_group" => true)], groups: [unavailable])
      writer.add("mail_item", id: 81, sender: 1, time: stamp + 6, subject: "Negatives", body: "Our holiday",
        sent: true, recipients: [filing], **extras)
    end
    png = File.binread(File.expand_path("../../public/icon.png", __dir__))
    jpeg = BoardImage.process!(StringIO.new(png))
    # A long run of standard JPEG comments crosses a protected record
    # boundary. Neither comments nor original dimensions belong online.
    with_comment = lambda do |value, copies|
      payload = "PRIVATE-IMAGE-FIXTURE-#{value}".b.ljust(60_000, "x")
      jpeg.byteslice(0, 2) + ("\xff\xfe".b + [payload.bytesize + 2].pack("n") + payload) * copies + jpeg.byteslice(2..)
    end
    original_images["Native caption"] = preserve_images ? png : jpeg
    original_images["Guest photo"] = preserve_images ? with_comment.call("guest", 8) : jpeg
    original_avatars["archive_guest"] = preserve_images ? with_comment.call("portrait", 1) : jpeg
    original_avatars["Author"] = preserve_images ? png : jpeg
    FileDownloadFixture.write(writer, "image", original_images["Native caption"], id: 1, post: 2, alt: "Native caption")
    FileDownloadFixture.write(writer, "image", original_images["Guest photo"], id: 2, post: 3, alt: "Guest photo")
    if citations
      writer.add("quote_ref", post: 3, target: 2, line: guest_body.lines.size, column: 4, body_sha256: Digest::SHA256.hexdigest(guest_body))
    end
    writer.add("inline_photo", image: 2, post: 3, line: 2, body_sha256: Digest::SHA256.hexdigest(guest_body)) if placement
    writer.image("avatar", original_avatars["Author"], member: 1)
    writer.image("avatar", original_avatars["archive_guest"], member: 3)
    FileDownloadFixture.write(writer, "attachment", archive, id: 11, post: 2, name: "Field notes.zip", released: true)
    FileDownloadFixture.write(writer, "attachment", legacy_gif, id: 12, post: 3, name: "Old photo.gif", released: true)
    FileDownloadFixture.write(writer, "attachment", damaged_jpeg, id: 13, post: 4, name: "Damaged photo.jpg", released: true)
    FileDownloadFixture.write(writer, "attachment", "Held bytes".b, id: 14, post: 2, name: "Held.txt", released: false)
    FileDownloadFixture.write(writer, "attachment", "<script>fixture()</script>".b, id: 15, post: 2, name: "Unsafe.html", released: true)
    FileDownloadFixture.write(writer, "attachment", "\x7fELFfixture".b, id: 16, post: 2, name: "Disguised.zip", released: true)
  end
  paths = root.glob("**/*", File::FNM_DOTMATCH).sort
  if ENV["CHECK_MAIL_DRAFTS"] == "yes"
    # Direct messages and envelopes have independent ID spaces. Repeated
    # direct IDs would make a draft's original reply impossible to identify.
    duplicate = Pathname.new(dir).join("duplicate").tap { |path| path.mkdir(0o700) }
    BoardMove::Package.new(duplicate).write("rubyboard") do |copy|
      BoardTransfer.new_file(copy.discussions) { |out| out.write(package.discussions.binread) }
      2.times { copy.add("message", id: 700, sender: 1, recipient: 2, time: stamp, body: "Same ID", read: true) }
    end
    bridge(engine, "write", duplicate, rejection: "Duplicate direct message")
  end
  review = bridge(engine, "write", input)
  if ENV["CHECK_PARTICIPATION"] == "yes" && engine.start_with?("phpbb")
    check_participation = lambda do |output|
      summary = output.lines.find { |line| line.start_with?('{"phpbb_participation"') }
      unless summary && JSON.parse(summary).fetch("phpbb_participation") == { "state" => "enabled", "pairs" => 2 }
        raise "phpBB participation should include exactly two registered-author topic pairs"
      end
    end
    check_participation.call(review)
  end
  attachment_issues = review.lines.filter_map do |line|
    row = JSON.parse(line) rescue nil
    row if row.is_a?(Hash) && row["kind"] == "attachment"
  end
  { 14 => "quarantine", 15 => "executable", 16 => "executable" }.each do |id, reason|
    raise "Missing held attachment issue #{id}" unless attachment_issues.any? { |row| row["id"] == id && row["reason"].include?(reason) }
  end
  summary = review.lines.find { |line| line.start_with?('{"warnings_by_kind"') }
  raise "Missing attachment warning counts" unless summary && JSON.parse(summary).dig("warnings_by_kind", "attachment") == attachment_issues.size
  digest = review[/APPLY=([0-9a-f]{64})/, 1] or raise "No approval digest"
  bridge(engine, "write", input, apply: "wrong", rejection: "changed")
  if snapshot
    bridge(engine, "write", input, apply: digest, rejection: "changed", access: "no")
    bridge(engine, "write", input, rejection: "PRESERVE_ACCESS", access: "invalid")
  end
  if check_rules
    raise "Rule evidence disclosed" if review.match?(/Staff wording|Suppressed wording|Unpublished correction|Detached wording/)
    opposite = BoardMove.restore_forum_rules? ? "no" : "yes"
    bridge(engine, "write", input, apply: digest, rejection: "changed", rules: opposite)
    bridge(engine, "write", input, rejection: "RESTORE_FORUM_RULES", rules: "invalid")
  end
  if draft_addresses
    bridge(engine, "write", input, apply: digest, rejection: "changed", drafts: "no")
    bridge(engine, "write", input, rejection: "PRESERVE_DRAFTS", drafts: "invalid")
    raise "Private draft text appeared in review" if review.include?("Not sent") || review.include?("Thursday")
  end
  if held_files
    bridge(engine, "write", input, apply: digest, rejection: "changed", post_files: "no")
    bridge(engine, "write", input, rejection: "PRESERVE_POST_FILES", post_files: "invalid")
    raise "Protected filename disclosed" if review.include?("Held.txt") || review.include?("Disguised.zip")
  end
  if preserve_images
    bridge(engine, "write", input, apply: digest, rejection: "changed", originals: "no")
    bridge(engine, "write", input, rejection: "PRESERVE_IMAGE_ORIGINALS", originals: "invalid")
  end
  if file_return
    bridge(engine, "write", input, apply: digest, rejection: "changed", mail_files: "no")
    raise "Private file label disclosed" if review.include?("Group.bin") || review.include?("Café.txt")
  end
  if protected_mail
    bridge(engine, "write", input, apply: digest, rejection: "changed", group_mail: "no")
    raise "Protected body in review" if review.include?("Held message") || review.include?("Private group")
  end
  opposite = ENV["RESTORE_PROFILE_FIELDS"] == "yes" ? "no" : "yes"
  bridge(engine, "write", input, apply: digest, rejection: "changed", restore: opposite)
  if site
    opposite = ENV["RESTORE_SITE_SETTINGS"] == "yes" ? "no" : "yes"
    bridge(engine, "write", input, apply: digest, rejection: "changed", restore_site: opposite)
  end
  raise "Rehearsal left media files" unless root.glob("**/*", File::FNM_DOTMATCH).sort == paths
  if key
    raise "Rehearsal left private records" unless JSON.parse(bridge(engine, "check-history", key)).fetch("history").empty?
  end
  committed = bridge(engine, "write", input, apply: digest)
  check_participation&.call(committed)
  if key
    expected = { "moderation" => 1, "revision" => 1, "report_note" => 1 }
    expected.merge!("removed" => 1, "hidden_file_head" => 1, "hidden_file_part" => 2) if hidden_files
    if preserve_images
      expected["image_original_head"] = 4
      expected["image_original_part"] = 5
    end
    if held_files
      expected["post_file_details"] = 2 if ENV["CHECK_FILE_DETAILS"] == "yes"
      expected["post_file_head"] = 3
      expected["post_file_part"] = 3
    end
    if draft_archive && ENV["CHECK_POST_DRAFTS"] == "yes"
      # Only the released starter attachment can use MyBB's own file store.
      archived_uploads = engine == "mybb18" ? 3 : 4
      expected.merge!("draft_original_head" => 3, "draft_original_part" => 3,
        "draft_upload_head" => archived_uploads, "draft_upload_part" => archived_uploads)
    end
    if BoardMove.draft_history?(engine) && BoardMove.preserve_drafts? && ENV["CHECK_MAIL_DRAFTS"] == "yes"
      expected.merge!("mail_draft_head" => 1, "mail_draft_part" => 1)
    end
    expected["poll_guest_count"] = 1 if engine.start_with?("smf")
    expected["photo_location"] = 1 if engine == "smf20" && placement
    expected["quote_location"] = 1 if citations
    expected["access_snapshot"] = 1 if snapshot
    expected["post_format"] = 4
    expected["post_like"] = 3 if ENV["CHECK_POST_LIKES"] == "yes" && !(engine == "smf21" && ENV["RESTORE_POST_LIKES"] == "yes")
    expected["post_control"] = 4 if ENV["CHECK_POST_CONTROLS"] == "yes"
    expected["member_evidence"] = 4
    expected["member_signature"] = 1 if ENV["CHECK_PRIVATE_SIGNATURE"] == "yes"
    if file_return
      expected["mail_file_head"] = engine.start_with?("phpbb") ? 6 : 7
      expected["mail_file_part"] = expected["mail_file_head"] + 1
    end
    expected["mail_thread"] = engine == "mybb18" ? 3 : 2 if history_links
    expected["mail_details"] = 3 if history_details
    expected["mail_deadline"] = 7
    expected["mail_deadline"] += 1 if file_return
    if ENV["CHECK_FOLDERS"] == "yes"
      expected["mail_deadline"] += engine.start_with?("phpbb") ? 2 : 1
      expected["mail_filing"] = 1 if engine.start_with?("phpbb")
      expected["mail_delivery"] = 1
      expected["mail_read_time"] = 2 unless engine == "mybb18"
    end
    expected["group_mail"] = 1 if protected_mail
    expected["mail_subject"] = 1 if engine == "mybb18"
    expected["mail_folder"] = 1 if ENV["CHECK_MAIL_FOLDERS"] == "yes"
    expected["member_contact"] = engine.start_with?("phpbb") ? 2 : 3 if ENV["CHECK_CONTACTS"] == "yes"
    expected["private_preference"] = 1 unless engine.start_with?("phpbb")
    if ENV["CHECK_PRIVATE_PREFERENCES"] == "yes"
      expected["private_preference"] = 6
      expected["profile_archive"] = 1
    end
    if engine == "phpbb30"
      expected["private_preference"] = expected.fetch("private_preference", 0) + 1
    end
    if check_alerts && %w[phpbb30 mybb18].include?(engine)
      expected["private_preference"] = expected.fetch("private_preference", 0) + 1
    end
    expected["discussion_link"] = 4 if ENV["CHECK_OLD_LINKS"] == "yes"
    expected["calendar_record_original"] = CalendarFixture.rows.size if check_calendar
    expected["inbox_original"] = InboxRecordFixture.rows.size if check_inbox_records
    expected["smiley_record_original"] = SmileyFixture.rows.size if check_smileys
    expected["notice_record_original"] = NoticeFixture.rows.size if check_notices
    expected["reason_record_original"] = ReasonFixture.rows.size if check_reasons
    expected["activity_record_original"] = ActivityFixture.rows.size if check_activity
    expected["help_record_original"] = HelpFixture.rows.size if check_help
    expected["forum_rule_original"] = 3 if check_rules
    expected["site_settings"] = 1 if site
    expected["member_display"] = displays.size if displays
    actual = JSON.parse(bridge(engine, "check-history", key)).fetch("history")
    # A reduced MyBB schema without the stock readtime field needs both
    # timestamps in protected storage. Stock MyBB writes them natively.
    if engine == "mybb18" && ENV["CHECK_FOLDERS"] == "yes" && actual.key?("mail_read_time")
      expected["mail_read_time"] = 2
    end
    changed = (actual.keys | expected.keys).reject { |kind| actual[kind] == expected[kind] }
    raise "History count changed for #{changed.join(', ')}" unless changed.empty?
  end
  if draft_addresses
    plain = Pathname.new(dir).join("unaddressed").tap { |path| path.mkdir(0o700) }
    bridge(engine, "read", plain, drafts: nil)
    native = []
    BoardMove::Package.new(plain).each { |row| native << row if row["type"] == "mail_draft" }
    raise "Unexpected native drafts" unless native.one?
    row = native.first
    raise "Draft metadata returned without opt-in" unless row["to"].empty? && row["bcc"].empty? &&
      !row.key?("reply") && row["imported_until"] == stamp + 7 * 86_400 && row["subject"] == "Not sent"
  end
  if held_files
    without_held = Pathname.new(dir).join("no-held").tap { |path| path.mkdir(0o700) }
    bridge(engine, "read", without_held, post_files: nil)
    files = []
    BoardMove::Package.new(without_held).each do |row|
      raise "Original details exposed without opt-in" if row.key?("source_file")
      files << row["name"] if row["type"] == "attachment"
    end
    raise "Held post files published as downloads" unless files.sort == ["Damaged photo.jpg.bin", "Field notes.zip", "Old photo.gif.bin"]
    puts "#{engine} default read kept three encrypted files off native downloads"
  end
  if preserve_images
    default_dir = Pathname.new(dir).join("rendered").tap { |path| path.mkdir(0o700) }
    bridge(engine, "read", default_dir, originals: nil)
    rendered = BoardMove::Package.new(default_dir)
    images = warnings = 0
    rendered.each do |row|
      warnings += 1 if row["type"] == "issue" && row["kind"] == "image_original"
      next unless %w[image avatar].include?(row["type"])
      bytes = rendered.bytes(row)
      size = BoardImage.jpeg_size(bytes)
      raise "Original avatar dimensions exposed" if row["type"] == "avatar" && size != [128, 128]
      raise "Metadata exposed on default read" if bytes.include?("PRIVATE-IMAGE-FIXTURE")
      images += 1
    end
    raise "Missing default photo or retention notice" unless images == 4 && warnings == 4
    root.glob("**/*").each do |path|
      raise "Original metadata on the native site" if path.file? && path.binread.include?("PRIVATE-IMAGE-FIXTURE")
    end
  end
  if protected_mail
    suppressed = Pathname.new(dir).join("suppressed").tap { |path| path.mkdir(0o700) }
    bridge(engine, "read", suppressed, group_mail: "no")
    omitted = BoardMove::Package.new(suppressed)
    warned = false
    omitted.each do |row|
      raise "Group message returned without consent" if row["body"] == "Held message"
      warned = true if row["type"] == "issue" && row["reason"].include?("PRESERVE_GROUP_MAIL")
    end
    raise "Missing group mail warning" unless warned
  end
  if file_return
    without_files = Pathname.new(dir).join("no-files").tap { |path| path.mkdir(0o700) }
    bridge(engine, "read", without_files, mail_files: "no")
    labels = []
    BoardMove::Package.new(without_files).each { |row| labels << row["name"] if row["type"] == "mail_file" }
    raise "Private files restored without opt-in" unless labels == (engine.start_with?("phpbb") ? ["Meeting.txt"] : [])
  end
  bridge(engine, "read", output)
  bridge(engine, "write", input, apply: digest, rejection: "already moved")

  returned = BoardMove::Package.new(output)
  records = Hash.new { |hash, key| hash[key] = [] }
  returned.each { |row| records[row["type"]] << row }
  FileDownloadFixture.details!(records) if ENV["CHECK_FILE_DETAILS"] == "yes"
  FileDownloadFixture.check!(records) if ENV["CHECK_FILE_DOWNLOADS"] == "yes"
  CalendarFixture.check!(records["calendar_record"]) if check_calendar
  if check_inbox_records
    InboxRecordFixture.check!(records["inbox_record"], records["member"].to_h { |row| row.values_at("id", "name") })
  end
  SmileyFixture.check!(records["smiley_record"]) if check_smileys
  NoticeFixture.check!(records["notice_record"]) if check_notices
  ReasonFixture.check!(records["reason_record"]) if check_reasons
  ActivityFixture.check!(records["activity_record"]) if check_activity
  HelpFixture.check!(records["help_record"]) if check_help
  if check_rules
    forums = {}
    BoardTransfer::Reader.new(returned.discussions).each { |row| forums[row["id"]] = row["name"] if row["type"] == "forum" }
    ForumRuleFixture.check!(engine, records["forum_rule"], forums)
  end
  members = records.fetch("member").to_h { |row| [row["id"], row["name"]] }
  if ENV["CHECK_MAIL_FOLDERS"] == "yes"
    folders = records.fetch("mail_folder").map { |r| [members.fetch(r["member"]), r.fetch("name")] }
    expected = [["Host", "Film"], ["Peer", "Café & prints"], ["Reader", "Café & prints"]]
    expected << ["Reader", "Long folder " + "x" * 80] if key
    expected << (engine.start_with?("smf") ? ["Host", "Trips"] : ["Author", "Saved"]) if ENV["CHECK_FOLDERS"] == "yes"
    raise "Missing or misdirected custom folders" unless folders.sort == expected.sort
    raise "Private folder name appeared in review" if review.include?("Café & prints") || review.include?("Long folder")
  end
  if ENV["CHECK_INBOX"] == "yes"
    policies = records.fetch("member").to_h { |row| [row["name"], row.fetch("receive_private_messages")] }
    raise "Native PM choice lost" unless policies.slice("Author", "Peer", "Host", "Reader") ==
      { "Author" => true, "Peer" => true, "Host" => true, "Reader" => false }
  end
  if ENV["CHECK_CONTACTS"] == "yes"
    pairs = records.fetch("contact").map { |row| [members[row["member"]], members[row["peer"]], row["added"]] }
    raise "Private contact changed" unless pairs.sort == [["Author", "Host", stamp - 20], ["Host", "Peer", nil], ["Host", "Reader", stamp - 10]]
  end
  if site
    settings = records.fetch("site_settings")
    raise "Board settings changed" unless settings.one? && settings.first.values_at("engine", "fields") == ["rubyboard", site]
  end
  if displays
    by_name = records.fetch("display").to_h { |r| [members.fetch(r.fetch("member")), r.fetch("settings")] }
    { 1 => "Author", 2 => "Host", 5 => "Peer", 6 => "Reader" }.each do |id, name|
      raise "Changed display settings for #{name}" unless by_name.fetch(name) == displays.fetch(id)
    end
  end
  if ENV["CHECK_POST_DRAFTS"] == "yes"
    saved = records["draft"]
    if engine == "smf20" && !draft_archive
      raise "Unsupported drafts" unless saved.empty? && review.include?("no stock draft storage")
    else
      raise "Missing forum drafts" unless saved.size == 3
      ["Darkroom", "Second roll", "Reply"].each_with_index do |subject, i|
        row = saved.find { |r| r["subject"] == subject }
        raise "Changed draft" unless row && members.fetch(row["member"]) == "Host" &&
          row["body"] == "Café & cinema\n[b]Unpublished #{i}[/b]" && row["time"] == stamp + i + 6 &&
          row["topic"].positive? == (i == 2)
      end
    end
    if draft_archive
      files = records["draft_file"]
      if engine == "mybb18"
        raise "Unsafe draft count exposure" unless review.include?("public thread attachment count")
      end
      raise "Unexpected encrypted draft file count" unless files.size == 4 && files.none? { |file| file["released"] }
      subjects = saved.to_h { |draft| [draft["id"], draft["subject"]] }
      files_by_content = files.to_h { |file| [returned.bytes(file), subjects.fetch(file["draft"])] }
      raise "Archived file linked to incorrect draft" unless files_by_content ==
        { "Unpublished\x00\xff".b => "Darkroom", "Reply" => "Reply", "MZunsafe" => "Darkroom", "Held" => "Darkroom" }
    elsif engine == "mybb18"
      files = records["draft_file"]
      raise "Draft file release policy changed" unless files.size == 1 && !files.first.fetch("released") &&
        files.first.fetch("draft") == saved.find { |r| r["subject"] == "Darkroom" }.fetch("id") &&
        returned.bytes(files.first) == "Unpublished\x00\xff".b && review.include?("public thread attachment count")
    else
      raise "Draft file fallback" unless records["draft_file"].empty? && review.include?("No native draft file destination")
    end
  end
  if ENV["CHECK_MAIL_DRAFTS"] == "yes"
    drafts = records["mail_draft"]
    if engine == "smf20" && !draft_archive
      raise "Unsupported draft appeared or no warning" unless drafts.empty? && review.include?("no native private draft")
    else
      raise "Unexpected draft count #{drafts.size}" unless drafts.size == 1
      draft = drafts.first
      raise "Protected deadline changed" if draft_addresses && draft["imported_until"] != stamp + 7 * 86_400
      raise "Draft changed" unless [members.fetch(draft["member"]), *draft.values_at("time", "body", "subject")] ==
        ["Host", stamp + 10, "Café & cinema\n[b]Thursday[/b]", "Not sent"]
      if engine.start_with?("phpbb") && !BoardMove.preserve_drafts?
        raise "phpBB acquired invented recipients" unless draft["to"].empty? && draft["bcc"].empty? && !draft["reply"]
      else
        original = records["mail_item"].find { |r| r["subject"] == "Club 1" }
        raise "Wrong draft reply" unless draft.values_at("reply_type", "reply") == ["mail_item", original["id"]]
        raise "Wrong draft recipients" unless draft["to"].map { |id| members.fetch(id) } == ["Author"] &&
          draft["bcc"].map { |id| members.fetch(id) } == ["Reader"]
      end
    end
  end
  if ENV["CHECK_MAIL_FILES"] == "yes"
    warnings = review.lines.filter_map do |line|
      next unless line.start_with?("{")
      row = JSON.parse(line)
      row["id"] if row["kind"] == "mail_file"
    end
    if file_return
      native = engine.start_with?("phpbb")
      raise "Missing private file warnings" unless warnings.sort == ((native ? 502 : 501)..507).to_a
      expected_files = {
        "Meeting.txt" => ["Club 1", "Private notes\x00\xff".b], "Absent.txt" => ["Club 2", "No sender".b],
        "Held.txt" => ["Club 1", "Held".b], "Disguised.txt" => ["Club 1", "MZunsafe".b],
        "Policy.pdf" => ["Club 1", "Forbidden".b], "Group.bin" => ["Private group", "Archive\x00\xff".b * 48_000],
        "Café.txt" => ["Single delivery", "Personal".b]
      }
      raise "Private file count changed" unless records["mail_file"].size == expected_files.size
      records["mail_file"].each do |file|
        subject, contents = expected_files.delete(file.fetch("name"))
        parent = records.fetch("mail_item").find { |item| item["id"] == file["mail"] }
        raise "Incorrect private attachment" unless parent && parent["subject"] == subject && !file["released"] &&
          returned.bytes(file) == contents && parent["imported_until"] == stamp + 7_200
      end
      raise "Missing held private files" unless expected_files.empty?
    elsif engine.start_with?("phpbb")
      raise "Wrong private file warnings" unless warnings.sort == [502, 503, 504, 505]
      raise "Expected exactly one private file" unless records["mail_file"].size == 1
      file = records["mail_file"].first
      letter = records.fetch("mail_item").find { |item| item["subject"] == "Club 1" }
      raise "Private file changed" unless file.values_at("mail", "name", "released", "time", "comment") ==
        [letter.fetch("id"), "Meeting.txt", false, stamp + 1, "Notes & plans"] && returned.bytes(file) == "Private notes\x00\xff".b
    else
      raise "Unsupported files unreported" unless warnings.sort == (501..505).to_a && records["mail_file"].empty?
    end
  end
  discussions = Hash.new { |hash, key| hash[key] = [] }
  BoardTransfer::Reader.new(returned.discussions).each { |row| discussions[row["type"]] << row }
  if key
    command = File.expand_path("../../bin/forum-move", __dir__)
    report, err, status = Open3.capture3({ "OFFLINE_COPY" => "yes" }, command, "compare-history", input.to_s, output.to_s)
    raise "Protected archive comparison failed #{err}" unless status.success? && JSON.parse(report)["matched"] == (hidden_files ? 7 : 3)
    if hidden_files
      destination = Pathname.new(dir).join("unopened.bin")
      env = { "OFFLINE_COPY" => "yes", "HIDDEN_FILE" => "#{hidden_origin}:14" }
      _, err, status = Open3.capture3(env, command, "extract-hidden-file", output.to_s, destination.to_s)
      raise "Hidden file extraction failed #{err}" unless status.success? && destination.binread == hidden_bytes
    end
    raw = output.join("records.jsonl").read + returned.discussions.read + review
    raise "History leaked" if raw.match?(/Private (staff fixture|previous version|note fixture)|Withdrawn evidence fixture|Former meeting/)
    if snapshot
      audit, err, status = Open3.capture3({ "OFFLINE_COPY" => "yes" }, command, "compare-access", input.to_s, output.to_s)
      raise "Access check failed #{err}" unless status.success? && JSON.parse(audit).fetch("archived") ==
        { "access_member" => 2, "access_group" => 1, "access_ban" => 1, "access_rule" => 1 }
      raise "Historical restriction visible outside the snapshot" if raw.include?("Historical club restriction")
    end
    archived = records.fetch("history").map { |r| r.fetch("record") }.select do |r|
      r["engine"] == "rubyboard" && r["kind"] != "access_snapshot"
    end
    raise "Missing private records" unless archived.size == 3 && archived.all? do |row|
      members[row["actor"]].to_s == "Host" && members[row["member"]].to_s == "Author" &&
        discussions.fetch("post").any? { |p| p["id"] == row["post"] && p["body"] == "Look at this" }
    end
  end
  forums = discussions.fetch("forum").to_h { |row| [row["name"], row["id"]] }
  private_branch = records.fetch("branch").find { |row| row["id"] == forums.fetch("Private") }
  raise "Forum hierarchy changed" unless private_branch && private_branch["parent"] == forums.fetch("Pictures")
  AccountFieldsFixture.check(records.fetch("member")) if ENV["CHECK_ACCOUNT_FIELDS"] == "yes"
  raise "Member records changed" unless members.values.sort == %w[Author Host Peer Reader archive_guest] && records.fetch("member").all? { |row| row["status"] == "restricted" }
  raise "Category punctuation changed" unless records.fetch("section").any? { |section| section["name"] == "Club & <field trips>" }
  root_forum = records.fetch("branch").find { |row| row["id"] == forums.fetch("Pictures") }
  raise "Description changed" unless root_forum["description"] == "Frühling & <Sommer> &#60;"
  posts = discussions.fetch("post")
  raise "Post author changed" unless posts.select { |row| row["author"].positive? }.map { |row| [row["body"], members[row["author"]]] }.sort == [["Hi", "Host"], ["Look at this", "Author"], [BoardTransfer::NO_TEXT, "Author"]].sort
  empty_post = posts.find { |row| BoardTransfer.original_body(row) == "" } or raise "Missing attachment-only post"
  guests = posts.select { |row| row["author"] == 0 }
  raise "Guest attribution changed" unless guests.map { |row| row["name"] } == ["Guest on holiday"]
  guest = guests.first
  if key
    if ENV["CHECK_PRIVATE_SIGNATURE"] == "yes"
      saved = records.fetch("member").select { |member| member.key?("archived_signature") }
      raise "Hidden signature lost or shown" unless saved.one? &&
        saved.first.values_at("name", "signature", "archived_signature") == ["Author", "", "[b]Cámara[/b]"]
    end
    if ENV["CHECK_POST_LIKES"] == "yes"
      likes = records.fetch("post_like").map do |like|
        body = posts.find { |post| post["id"] == like["post"] }.fetch("body")
        [body, members.fetch(like["member"]), like.fetch("time")]
      end
      raise "Post thanks changed" unless likes.sort == [["Hi", "Author", stamp + 1], ["Look at this", "Host", 0], ["Look at this", "Peer", stamp + 3]]
    end
    PostRenderFixture.verify!(posts, records.fetch("post_render")) if ENV["CHECK_POST_RENDER"] == "yes"
    PostControlFixture.verify!(posts, records.fetch("post_control")) if ENV["CHECK_POST_CONTROLS"] == "yes"
    modes = records.fetch("post_format").to_h { |row| [row.fetch("post"), row.fetch("markup")] }
    raise "Missing post formats" unless modes.size == 4
    posts.each do |post|
      expected = if post == guest
        "bbcode"
      elsif post.fetch("body") == "Look at this"
        "markdown"
      else
        "plain"
      end
      raise "Post format assigned to wrong text" unless modes.fetch(post.fetch("id")) == expected
    end
  end
  if placement
    layout = records.fetch("inline_photo")
    photo = records.fetch("image").find { |item| item["post"] == guest["id"] }
    raise "Inline photo placement lost" unless layout.one? && layout.first.values_at("post", "image", "line", "body_sha256") ==
      [guest["id"], photo.fetch("id"), 2, Digest::SHA256.hexdigest(guest["body"])]
    caption = guest.fetch("body").lines.fetch(1).chomp
    syntax = case engine
    when "smf20" then "[Photo attached below]"
    when "smf21" then "[attach id=#{photo.fetch("id")}][/attach]"
    when "mybb18" then "[attachment=#{photo.fetch("id")}]"
    else %r{\A\[attachment=\d+\].*\[/attachment\]\z}
    end
    raise "Wrong native inline syntax" unless syntax === caption
    guest_body = guest_body.sub("{{photo:2}}", caption)
  end
  raise "Guest post changed" unless guest["body"] == guest_body
  photo_post = discussions.fetch("post").find { |row| row["body"] == "Look at this" }
  if citations
    link = records.fetch("quote_ref")
    raise "Quote reference not remapped" unless link.one? && link.first.values_at("post", "target", "line", "column", "body_sha256") ==
      [guest["id"], photo_post["id"], guest_body.lines.size, 4, Digest::SHA256.hexdigest(guest_body)]
  end
  edit = records.fetch("edit").find { |row| row["post"] == photo_post["id"] }
  raise "Missing edit time" unless edit && edit["time"] == stamp + 5
  raise "Wrong edit count" unless edit["count"] == (engine.start_with?("phpbb") ? 3 : 1)
  if engine.start_with?("smf")
    raise "Guessed an SMF editor" if edit.key?("editor")
  else
    raise "Editor mismatch" unless members[edit["editor"]] == "Author"
  end
  expected_reason = engine == "smf20" ? nil : "Public source reason"
  raise "Wrong edit reason" unless edit["reason"] == expected_reason
  raise "Image lost attribution" unless records.fetch("image").map { |row| row["post"] }.sort == [photo_post["id"], guests.first["id"]].sort
  raise "Avatar lost attribution" unless records.fetch("avatar").map { |row| members[row["member"]] }.sort == %w[Author archive_guest]
  if preserve_images
    records.fetch("image").each do |row|
      raise "Changed photo original" unless returned.bytes(row) == original_images.fetch(row["alt"])
    end
    records.fetch("avatar").each do |row|
      raise "Changed avatar original" unless returned.bytes(row) == original_avatars.fetch(members.fetch(row["member"]))
    end
    puts "#{engine} recovered four exact image originals. Public files and default read contained only processed JPEGs."
  else
    raise "Image data changed" unless records.fetch("image").all? { |row| BoardImage.jpeg_size(returned.bytes(row)).all?(&:positive?) } &&
      records.fetch("avatar").all? { |row| BoardImage.jpeg_size(returned.bytes(row)) == [128, 128] }
  end
  documents = records.fetch("attachment").to_h { |row| [row["name"], row] }
  expected_documents = {
    "Field notes.zip" => [archive, photo_post["id"]],
    "Old photo.gif.bin" => [legacy_gif, guests.first["id"]],
    "Damaged photo.jpg.bin" => [damaged_jpeg, empty_post["id"]]
  }
  if held_files
    expected_documents["Held.txt"] = ["Held bytes".b, photo_post["id"]]
    expected_documents["Unsafe.html"] = ["<script>fixture()</script>".b, photo_post["id"]]
    expected_documents["Disguised.zip"] = ["\x7fELFfixture".b, photo_post["id"]]
  end
  raise "Attachment set changed" unless documents.keys.sort == expected_documents.keys.sort &&
    records.fetch("attachment").size == expected_documents.size
  expected_documents.each do |name, (bytes, post_id)|
    row = documents.fetch(name)
    raise "Attachment bytes or post association changed" unless returned.bytes(row) == bytes && row["post"] == post_id && row["released"] != true
  end
  poll = records.fetch("poll").first
  raise "Poll totals changed" unless poll && poll.values_at("question", "options", "counts") == ["When?", ["Now", "Later"], [0, 2]]
  ballots = records.fetch("poll_ballot").map { |row| [row["topic"], members[row["member"]], row["choice"]] }.sort
  raise "Poll attribution changed" unless ballots == %w[Author Host].map { |name| [poll["topic"], name, 2] }
  if history_links
    letters = (records.fetch("message") + records.fetch("mail_item")).to_h { |r| [r.values_at("type", "id"), r["body"]] }
    pairs = records.fetch("mail_thread").map do |r|
      [letters.fetch(r.values_at("letter_type", "letter")), letters.fetch(r.values_at("root_type", "root"))]
    end
    raise "Wrong conversation root" unless pairs.sort == [["Long title", "private"], ["Private café & film 2", "Private café & film 1"], ["Held message", "private"]].sort
  end
  if history_details
    raise "Changed private edit or parser fields" unless records.fetch("message").find { |r| r["body"] == "private" }["details"] == letter_fields[:details]
    raise "Lost original sender name" unless records.fetch("mail_item").find { |r| r["subject"] == "Club 4" }.dig("details", "fields", "from_name") == "Earlier display &amp; spelling"
    raise "Missing private icon" unless records.fetch("mail_item").find { |r| r["subject"] == "Club 2" }.dig("details", "fields", "icon") == 5
  end
  conversation = records.fetch("message").find { |row| row["body"] == "private" }
  raise "Expired message returned" unless review.include?("expired before import") && records.fetch("message").none? { |row| row["body"] == "Expired" }
  raise "Future message returned" unless review.include?("future sent date") && records.fetch("message").none? { |row| row["body"] == "Future" }
  raise "Historical message missing" unless records.fetch("message").any? { |row| row["body"] == "Retained" }
  raise "Private message changed" unless conversation && conversation["subject"] == "Café & <trip>" && !conversation["read"] &&
    members[conversation["sender"]] == "Author" && members[conversation["recipient"]] == "Host"
  longer = records.fetch("message").find { |row| row["body"] == "Long title" }
  expected_subject = engine == "mybb18" && !key ? "Conversation" : "L" * 130
  raise "Long subject or message lost" unless longer && longer["subject"] == expected_subject && longer["read"]
  if engine == "mybb18"
    raise "Missing subject conversion issue" unless review.include?("message_subject")
    raise "Private subject disclosed in review" if review.include?("L" * 130)
    if key
      raise "Long subject deadline changed" unless longer["imported_until"] == stamp + 1 + 180 * 86_400
    end
  end
  MailFixture.compare(output, %w[Author Host Peer Reader].each.with_index(1).to_h { |name, id| [id, members.key(name)] }, stamp)
  if ENV["CHECK_FOLDERS"] == "yes"
    raise "Missing group review issue" unless review.downcase.include?("group addressing unavailable")
    protected_letters = (records["mail_item"] + records["message"]).select { |record| record["body"] == "Held message" }
    if protected_mail
      raise "Wrong number of recovered letters" unless protected_letters.one?
      group_letter = protected_letters.first
      expected_name = engine.start_with?("phpbb") ? "Former club" : "Film Club"
      raise "Live group exposed" unless group_letter["groups"] == [{ "retired" => true, "name" => expected_name, "blind" => true }]
      raise "Changed private deadline" unless group_letter["imported_until"] == stamp + 7_200
      delivery = group_letter.fetch("recipients")
      raise "Unexpected historical recipient" unless delivery.one? && members[delivery.first.fetch("member")] == "Reader" &&
        delivery.first.values_at("blind", "via_group", "kept") == [true, true, true]
    else
      raise "Group delivery expanded" if protected_letters.any?
    end
    club = records.fetch("access_group").find { |group| group.fetch("name").end_with?("Film Club") }
    assigned = records.fetch("access_member").select { |row| row["active"] && row["group"] == club.fetch("id") }
    raise "Private group changed" unless assigned.map { |row| members.fetch(row["member"]) } == ["Peer"]
    filed = records.fetch("mail_item").find { |item| item["subject"] == "Negatives" }
    raise "Missing filed message" unless filed && filed["sent"] && filed["recipients"].size == 1
    delivery = filed["recipients"].first
    raise "Lost delivery" unless members.fetch(delivery["member"]) == "Host" &&
      delivery.values_at("read", "kept", "replied", "inbox") == [true, true, true, false]
    labels = engine.start_with?("smf") ? ["Film", "Trips"] : ["Film"]
    raise "Missing label" unless delivery.fetch("labels").sort == labels
    if key
      if ENV["CHECK_COPY_STATE"] == "yes"
        raise "Sent action changed" unless filed["sent_state"] == { "important" => true, "action" => "replied", "action_at" => stamp + 17 }
        raise "Recipient action changed" unless delivery["state"] == { "important" => true, "action" => "forwarded", "action_at" => stamp + 15 }
      end
      raise "Known direct read time lost" unless longer["read_at"] == stamp + 13
      raise "Known recipient read time lost" unless delivery["read_at"] == stamp + 14
      raise "Forward actions lost" unless delivery["forwarded"] && delivery["forwarded_message"]
    end
    raise "Missing sent folder" if engine == "mybb18" && filed["sent_labels"] != ["Saved"]
    if engine.start_with?("phpbb")
      sent = records.fetch("mail_item").find { |item| item["subject"] == "Contact sheet" }
      raise "Missing sent folder" unless sent && sent["sent_labels"] == ["Saved"]
      raise "Missing group rename warning" unless review.include?("destination group name")
      raise "Missing group folder warning" unless review.include?("sent labels omitted")
      raise "Ambiguous group folder" unless filed["sent_labels"] == (key ? ["Saved"] : nil)
      group = filed.fetch("groups").first
      raise "Wrong header" unless group["blind"] && delivery["via_group"] && delivery["forwarded_message"] &&
        records.fetch("access_group").any? { |row| row["id"] == group["id"] && row["name"].include?("Film Club") }
    end
  end
  follows = records.fetch("follow").map { |row| row["kind"] }.sort
  expected_follows = []
  expected_follows << "bookmark" if key || engine.start_with?("phpbb")
  expected_follows << "subscription" if key || engine != "phpbb30"
  raise "Follow records changed" unless follows == expected_follows
  if engine == "phpbb30" || (check_alerts && engine == "mybb18")
    raise "Missing watch warning" unless review.include?("Watch left inactive")
  end
  if !key && engine == "phpbb30"
    raise "Missing subscription warning" unless review.include?("Prepare protected history")
  end
  puts "#{engine} passed private move, account/tree/post/poll/PM/follow/media checks, rollback and replay rejection"
end
