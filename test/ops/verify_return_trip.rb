# Compare two native reads of the synthetic forum_move.rb fixture, before
# and after rails_return_trip.rb and a write to a second, empty native board.
require_relative "../../lib/board_transfer"
require_relative "../../lib/board_move"
require_relative "../../lib/board_move/package"
require_relative "../../app/models/board_image"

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

class NativeFixture
  def initialize(path, engine)
    @package = BoardMove::Package.new(path)
    @rows = Hash.new { |hash, key| hash[key] = [] }
    @package.each { |row| @rows[row["type"]] << row }
    raise "Wrong fixture" unless @package.engine == engine
    BoardTransfer::Reader.new(@package.discussions).each { |row| @rows[row["type"]] << row }
    if ENV["CHECK_QUOTES"] == "yes"
      @quotes = @rows["quote_ref"].map do |r|
        post = @rows["post"].find { |p| p["id"] == r["post"] }
        target = @rows["post"].find { |p| p["id"] == r["target"] }
        raise "Quote referenced wrong post" unless target && target["body"] == "Look at this" && post && post["body"].start_with?("Guest post")
        line = post["body"].lines.fetch(r["line"] - 1)
        raise "Quote header not linked" unless line.byteslice(r["column"]..) == "[quote=Author]Look at this[/quote]" &&
          r["body_sha256"] == Digest::SHA256.hexdigest(post["body"])
        [r["line"], r["column"], target["body"]]
      end
      raise "Quote missing" unless @quotes.one?
    end
    if ENV["CHECK_INLINE_PHOTOS"] == "yes"
      photos = @rows["image"].to_h { |row| [row.fetch("id"), row] }
      @placed = @rows["inline_photo"].map do |record|
        post = @rows["post"].find { |row| row["id"] == record["post"] }
        photo = photos.fetch(record.fetch("image"))
        raise "Changed photo layout" unless post && post["id"] == photo["post"] && record["line"] == 2 &&
          Digest::SHA256.hexdigest(post["body"]) == record["body_sha256"]
        lines = post["body"].lines
        marker = lines.fetch(1).chomp
        expected = case engine
        when "mybb18" then "[attachment=#{photo["id"]}]"
        when "smf20" then "[Photo attached below]"
        when "smf21" then "[attach id=#{photo["id"]}][/attach]"
        else %r{\A\[attachment=\d+\].*\[/attachment\]\z}
        end
        raise "Unverified marker" unless expected === marker
        lines[1] = "[verified local photograph]\n"
        post["body"] = lines.join
        [post["body"], record["line"], photo["alt"]]
      end
      raise "Missing inline photo" unless @placed.one?
    end
    @members = index("member", "name").merge(0 => "Anonymous")
    @forums = index("forum", "name").merge(0 => "Root")
    @topics = index("topic", "title")
    if ENV["CHECK_TOPIC_VIEWS"] == "yes"
      totals = @rows["topic"].to_h { |row| row.values_at("title", "views") }
      raise "Topic views lost or reassigned" unless totals == { "Café" => 0, "Europe" => 94_217 }
    end
    @posts = index("post", "body")
  end

  def image_value(row)
    bytes = @package.bytes(row)
    BoardMove.preserve_image_originals? ? Digest::SHA256.hexdigest(bytes) : BoardImage.jpeg_size(bytes)
  end

  def summary
    raise "An account became active" unless @rows["member"].all? { |r| r["status"] == "restricted" }
    raise "A source file was released" if @rows["attachment"].any? { |r| r["released"] }
    result = {
      members: mapped("member") { |r| r.values_at("name", "signature", "time") },
      sections: mapped("section") { |r| r["name"] },
      forums: mapped("branch") { |r| [@forums.fetch(r["id"]), @forums.fetch(r["parent"]), r["description"]] },
      topics: mapped("topic") { |r| r.values_at("title", "pinned", "locked") },
      posts: mapped("post") { |r| [@members.fetch(r["author"]), *r.values_at("name", "time"), BoardTransfer.original_body(r)] },
      edits: mapped("edit") { |r| [@posts.fetch(r["post"]), @members[r["editor"]], *r.values_at("time", "count", "reason")] },
      polls: mapped("poll") { |r| [@topics.fetch(r["topic"]), *r.values_at("question", "options", "counts", "max_choices", "guest_voters")] },
      choices: mapped("poll_ballot") { |r| [@topics.fetch(r["topic"]), @members.fetch(r["member"]), r["choice"]] },
      follows: mapped("follow") { |r| [@topics.fetch(r["topic"]), @members.fetch(r["member"]), r["kind"]] },
      messages: mapped("message") { |r| [@members.fetch(r["sender"]), @members.fetch(r["recipient"]), *r.values_at("body", "subject", "time", "read", "read_at")] },
      mail: mapped("mail_item") do |r|
        copies = r.fetch("recipients").map do |copy|
          [@members.fetch(copy["member"]), copy["blind"], copy["kept"], copy["kept"] && copy["read"]]
        end
        [@members.fetch(r["sender"]), *r.values_at("body", "subject", "time", "sent"), copies.sort_by(&:first)]
      end,
      files: mapped("attachment") { |r| [@posts.fetch(r["post"]), r["name"], Digest::SHA256.hexdigest(@package.bytes(r))] },
      photos: mapped("image") { |r| [@posts.fetch(r["post"]), r["alt"], image_value(r)] },
      avatars: mapped("avatar") { |r| [@members.fetch(r["member"]), image_value(r)] }
    }
    result[:file_details] = FileDownloadFixture.details!(@rows) if ENV["CHECK_FILE_DETAILS"] == "yes"
    result[:downloads] = FileDownloadFixture.check!(@rows) if ENV["CHECK_FILE_DOWNLOADS"] == "yes"
    AccountFieldsFixture.check(@rows["member"]) if ENV["CHECK_ACCOUNT_FIELDS"] == "yes"
    if ENV["CHECK_MEMBER_EVIDENCE"] == "yes"
      details = @rows["member"].select { |row| row["email"] || row["earlier_name"] }
      result[:member_evidence] = details.map { |row| row.values_at("name", "email", "earlier_name") }.sort
      expected = %w[Author Host Peer Reader].map do |name|
        [name, "#{name.downcase}@example.invalid", ("Márta López" if name == "Author")]
      end
      raise "Incorrect original member details" unless result[:member_evidence] == expected
    end
    if ENV["CHECK_PRIVATE_SIGNATURE"] == "yes"
      saved = @rows["member"].select { |member| member.key?("archived_signature") }
      raise "Hidden signature lost or shown" unless saved.one? &&
        saved.first.values_at("name", "signature", "archived_signature") == ["Author", "", "[b]Cámara[/b]"]
      result[:hidden_signature] = saved.first.values_at("name", "signature", "archived_signature")
    end
    if ENV["CHECK_POST_LIKES"] == "yes"
      result[:post_likes] = mapped("post_like") { |row| [@posts.fetch(row["post"]), @members.fetch(row["member"]), row.fetch("time")] }
      raise "Post thanks changed" unless result[:post_likes].size == 3
    end
    if ENV["CHECK_MAIL_THREADS"] == "yes"
      letters = (@rows["message"] + @rows["mail_item"]).to_h { |r| [r.values_at("type", "id"), r["body"]] }
      result[:mail_threads] = mapped("mail_thread") do |r|
        [letters.fetch(r.values_at("letter_type", "letter")), letters.fetch(r.values_at("root_type", "root"))]
      end
      raise "Missing private conversations" unless result[:mail_threads].size == 3
    end
    if ENV["CHECK_MAIL_DETAILS"] == "yes"
      result[:mail_details] = (@rows["message"] + @rows["mail_item"]).filter_map { |r| r.values_at("body", "details") if r["details"] }.sort
      raise "Missing original private metadata" unless result[:mail_details].size == 3
    end
    if ENV["CHECK_COPY_STATE"] == "yes"
      letter = @rows["mail_item"].find { |item| item["subject"] == "Negatives" }
      result[:copy_state] = [letter.fetch("sent_state"), letter.fetch("recipients").first.fetch("state")]
    end
    if ENV["CHECK_POST_CONTROLS"] == "yes"
      PostControlFixture.verify!(@rows.fetch("post"), @rows.fetch("post_control"))
      result[:post_controls] = mapped("post_control") do |row|
        [@posts.fetch(row["post"]), *row.values_at("counted", "edit_locked", "show_signature"), @posts[row["reply_to"]]]
      end
    end
    if ENV["CHECK_POST_RENDER"] == "yes"
      PostRenderFixture.verify!(@rows.fetch("post"), @rows.fetch("post_render"))
      result[:post_render] = mapped("post_render") { |row| [@posts.fetch(row["post"]), row.fetch("source")] }
    end
    if ENV["CHECK_POST_FORMATS"] == "yes"
      formats = mapped("post_format") { |row| [@posts.fetch(row["post"]), row.fetch("markup")] }
      raise "Wrong post formats" unless formats.size == 4 && formats.to_h["Look at this"] == "markdown" &&
        formats.to_h["Hi"] == "plain" && formats.to_h[BoardTransfer::NO_TEXT] == "plain" &&
        formats.any? { |text, mode| text.start_with?("Guest post") && mode == "bbcode" }
      result[:post_formats] = formats
    end
    if ENV["CHECK_POST_SUBJECTS"] == "yes"
      subjects = @rows["post"].select { |post| post.key?("subject") }
      raise "Individual subjects lost or changed" unless subjects.map { |post| post["subject"] } == ["Cámara & prints", ""]
      raise "Subject moved to another reply" unless subjects.first.fetch("body").start_with?("Guest post") &&
        BoardTransfer.original_body(subjects.last).empty?
      result[:post_subjects] = subjects.map { |post| [post["time"], post["subject"]] }
    end
    if ENV["CHECK_CALENDAR"] == "yes"
      result[:calendar] = CalendarFixture.check!(@rows["calendar_record"])
    end
    if ENV["CHECK_INBOX_RECORDS"] == "yes"
      result[:inbox_records] = InboxRecordFixture.check!(@rows["inbox_record"], @members)
    end
    if ENV["CHECK_SMILEY_CATALOG"] == "yes"
      result[:smileys] = SmileyFixture.check!(@rows["smiley_record"])
    end
    if ENV["CHECK_NOTICES"] == "yes"
      result[:notices] = NoticeFixture.check!(@rows["notice_record"])
    end
    if ENV["CHECK_REASONS"] == "yes"
      result[:reasons] = ReasonFixture.check!(@rows["reason_record"])
    end
    if ENV["CHECK_ACTIVITY"] == "yes"
      result[:activity] = ActivityFixture.check!(@rows["activity_record"])
    end
    if ENV["CHECK_HELP"] == "yes"
      result[:help_catalog] = HelpFixture.check!(@rows["help_record"])
    end
    if ENV["CHECK_FORUM_RULES"] == "yes"
      ForumRuleFixture.check!(@package.engine, @rows["forum_rule"], @forums)
      result[:forum_rules] = @rows["forum_rule"].map { |r| [@forums.fetch(r["forum"]), r.except("forum")] }.sort_by(&:first)
    end
    if ENV["CHECK_RANKS"] == "yes"
      ranks = @rows["rank"].to_h { |row| [row.fetch("id"), row.except("id").sort] }
      result[:ranks] = ranks.values.sort_by { |row| JSON.generate(row) }
      result[:titles] = mapped("rank_holder") { |row| [@members.fetch(row["member"]), ranks.fetch(row["rank"])] }
      raise "Missing rank records" unless ranks.size == 2 && result[:titles].one? && result[:titles].first.first == "Reader"
    end
    if ENV["CHECK_ARTWORK"] == "yes"
      definitions = @rows["artwork"].to_h do |r|
        [r.values_at("kind", "id"), [r.except("file", "id", "forum").sort, @forums.fetch(r["forum"]), Digest::SHA256.hexdigest(@package.bytes(r))]]
      end
      result[:artwork] = definitions.values.sort_by { |row| JSON.generate(row) }
      result[:artwork_variants] = @rows["artwork_variant"].map do |r|
        [definitions.fetch(["smiley", r["smiley"]]), r["smiley_set"], Digest::SHA256.hexdigest(@package.bytes(r))]
      end
      result[:artwork_links] = mapped("artwork_link") do |r|
        parent = (r["kind"] == "topic" ? @topics : @posts).fetch(r["target"])
        [r["kind"], parent, definitions.fetch(["icon", r["icon"]])]
      end
      raise "Artwork fixture lost a definition or link" unless definitions.size == 2 &&
        @rows["artwork_link"].map { |r| r["kind"] }.sort == %w[post topic]
      expected_variants = @package.engine.start_with?("smf") ? 1 : 0
      raise "Wrong alternate smiley count" unless result[:artwork_variants].size == expected_variants
    end
    if ENV["CHECK_MAIL_FOLDERS"] == "yes"
      result[:mail_folders] = mapped("mail_folder") { |row| [@members.fetch(row["member"]), row["name"]] }
      raise "Missing empty folder" unless result[:mail_folders].include?(["Reader", "Café & prints"])
      if ENV["CHECK_HISTORY"] == "yes" && !result[:mail_folders].include?(["Reader", "Long folder " + "x" * 80])
        raise "Missing protected folder"
      end
    end
    if ENV["CHECK_CONTACTS"] == "yes"
      result[:contacts] = mapped("contact") do |row|
        [@members.fetch(row.fetch("member")), @members.fetch(row.fetch("peer")), row.fetch("added")]
      end
      raise "Private contact count changed" unless result[:contacts].size == 3
    end
    if ENV["CHECK_INBOX"] == "yes"
      choices = mapped("member") { |row| [row["name"], row.fetch("receive_private_messages")] }
      raise "Member inbox choices lost" unless choices.to_h.values_at("Author", "Reader") == [true, false]
      pairs = @rows["preference"].filter_map do |row|
        [row.fetch("kind"), @members.fetch(row["member"]), @members.fetch(row["peer"])] if row["peer"]
      end
      result[:inboxes] = [choices, pairs.sort]
    end
    if ENV["CHECK_PRIVATE_PREFERENCES"] == "yes"
      result[:saved_searches] = mapped("saved_search") do |r|
        [@members.fetch(r["member"]), @forums.fetch(r["forum"]), r["name"], r.fetch("filters").sort, @members[r["author_id"]]]
      end
      result[:private_profile] = mapped("profile_archive") do |r|
        [@members.fetch(r.fetch("member")), *r.values_at("engine", "field", "label", "value", "fingerprint", "personal")]
      end
      result[:quiet_choices] = @rows["preference"].filter_map do |r|
        next unless %w[archive mute quiet].include?(r["kind"])
        [r["kind"], @members.fetch(r.fetch("member")), @members[r["peer"]], @forums[r["forum"]]]
      end.sort
      raise "Missing saved searches" unless result[:saved_searches].size == 2 && result[:saved_searches].any? { |s| s.last == "Author" }
      raise "Missing private field" unless result[:private_profile].size == 1 && result[:private_profile].first.last == false
      raise "Missing private choices" unless result[:quiet_choices].map(&:first) == %w[archive mute quiet]
    end
    if ENV["CHECK_READ_MARKS"] == "yes"
      marks = @rows["preference"].select { |row| row["kind"] == "read" }
      result[:read_positions] = marks.map do |row|
        [@members.fetch(row["member"]), @topics.fetch(row["topic"]), @posts.fetch(row["post"])]
      end
      raise "First unread changed" unless result[:read_positions] == [["Host", "Café", "Look at this"]]
    end
    if ENV["CHECK_OLD_LINKS"] == "yes"
      result[:board_pins] = mapped("board_pin") { |row| @topics.fetch(row["topic"]) }
      raise "Board pin changed" unless result[:board_pins] == ["Café"]
      { "forum" => @forums, "post" => @posts, "topic" => @topics }.each do |target, index|
        key = "#{target}_alias"
        kept = @rows[key].select { |row| row.fetch("source") == "camera" }
        raise "Old address lost" unless kept.one?
        result[key] = [kept.first.fetch("old_id"), index.fetch(kept.first.fetch(target))]
      end
    end
    if ENV["CHECK_SITE_SETTINGS"] == "yes"
      settings = mapped("site_settings") { |row| [row.fetch("engine"), row.fetch("fields").sort] }
      raise "Board settings lost" unless settings.one? && settings.first.last.to_h.fetch("name") == "Darkroom & Café"
      result[:site_settings] = settings
    end
    if ENV["CHECK_DISPLAY"] == "yes"
      settings = mapped("display") { |row| [@members.fetch(row.fetch("member")), row.fetch("settings")] }
      raise "Missing member settings" unless settings.size >= 4 && settings.map(&:first).uniq.size == settings.size
      raise "Regional clock lost" unless settings.to_h.fetch("Author").fetch("zone") == "Europe/Madrid"
      raise "Original daylight settings lost" unless settings.to_h.fetch("Peer").values_at("offset", "dst", "dst_active") == [-210, 2, 1]
      result[:display] = settings
      if ENV["CHECK_ALERTS"] == "yes"
        choices = settings.to_h.transform_values { |fields| fields["alerts"] }.compact
        raise "Changed alerts" unless choices.fetch("Author").values_at("reply", "new_topic", "mention") == [false, true, true] &&
          choices.fetch("Host").values_at("reply", "new_topic", "mention") == [true, false, false] &&
          choices.fetch("Reader").fetch("rules").any?
        result[:alert_settings] = choices
        watches = @rows["preference"].select { |row| row["kind"] == "watch" }
        result[:watches] = watches.map { |r| [@members.fetch(r["member"]), @forums.fetch(r["forum"])] }
        raise "Missing or duplicate forum watch" unless result[:watches] == [["Author", "Pictures"]]
      end
    end
    result[:placements] = @placed if @placed
    result[:quotes] = @quotes if @quotes
    if ENV["CHECK_POST_DRAFTS"] == "yes"
      drafts = @rows["draft"].to_h { |r| [r["id"], r["subject"]] }
      result[:forum_drafts] = @rows["draft"].map do |r|
        [@members.fetch(r["member"]), @forums.fetch(r["forum"]), @topics[r["topic"]],
          *r.values_at("subject", "time", "body", "markup", "expires_at")]
      end.sort_by { |draft| draft[3] }
      result[:draft_files] = @rows["draft_file"].map do |r|
        [drafts.fetch(r["draft"]), *r.values_at("name", "released", "time"), Digest::SHA256.hexdigest(@package.bytes(r))]
      end.sort_by { |file| file[1] }
      archive = BoardMove.preserve_drafts?
      raise "Forum drafts changed" unless result[:forum_drafts].size == (@package.engine == "smf20" && !archive ? 0 : 3)
      expected_files = archive ? 4 : (@package.engine == "mybb18" ? 1 : 0)
      raise "Draft files changed" unless result[:draft_files].size == expected_files
    end
    if ENV["CHECK_MAIL_DRAFTS"] == "yes"
      letters = index("mail_item", "subject")
      result[:unsent] = @rows["mail_draft"].map do |r|
        [@members.fetch(r["member"]), *r.values_at("subject", "time", "body", "reply_type"),
          letters[r["reply"]], r["to"].map { |id| @members.fetch(id) }, r["bcc"].map { |id| @members.fetch(id) }]
      end
      if @package.engine.start_with?("phpbb") && BoardMove.preserve_drafts?
        result[:draft_deadlines] = @rows["mail_draft"].map do |r|
          raise "Lost protected draft deadline" unless r.fetch("imported_until") > r.fetch("time")
          [@members.fetch(r["member"]), r.fetch("imported_until")]
        end
      end
      raise "Missing drafts" unless result[:unsent].size == (@package.engine == "smf20" && !BoardMove.preserve_drafts? ? 0 : 1)
    end
    if ENV["CHECK_MAIL_FILES"] == "yes"
      subjects = index("mail_item", "subject")
      result[:private_files] = @rows["mail_file"].map do |r|
        [subjects.fetch(r["mail"]), *r.values_at("name", "comment", "released", "time"), Digest::SHA256.hexdigest(@package.bytes(r))]
      end
      if ENV["PRESERVE_MAIL_FILES"] == "yes"
        raise "Missing protected files" unless result[:private_files].size == 7
        files = @rows["mail_file"].group_by { |row| row.fetch("mail") }
        result[:file_deadlines] = @rows["mail_item"].filter_map do |row|
          next unless files.key?(row["id"])
          [row["subject"], row.fetch("imported_until"), files[row["id"]].size]
        end.sort
        raise "Wrong private attachment owners" unless result[:file_deadlines].size == 4
      else
        raise "Private files changed" unless result[:private_files].size == (@package.engine.start_with?("phpbb") ? 1 : 0)
      end
    end
    if ENV["CHECK_FOLDERS"] == "yes"
      groups = @rows["access_group"].to_h { |group| [group["id"], group["name"]] }
      club_id = groups.key(groups.values.find { |name| name.end_with?("Film Club") })
      raise "Missing group" unless club_id
      result[:memberships] = @rows["access_member"].filter_map do |row|
        @members.fetch(row["member"]) if row["active"] && row["group"] == club_id
      end.sort
      raise "Membership changed or pending member assigned" unless result[:memberships] == ["Peer"]
      result[:filings] = mapped("mail_item") do |letter|
        headers = letter.fetch("groups", []).map do |group|
          next [group.fetch("name"), group["blind"]] if group["retired"]
          name = groups.fetch(group.fetch("id"))
          raise "Wrong group" unless name.end_with?("Film Club")
          [name, group["blind"]]
        end
        deliveries = letter["recipients"].map do |copy|
          [@members.fetch(copy["member"]), copy.fetch("labels", []).sort,
            *copy.values_at("inbox", "via_group", "replied", "forwarded", "forwarded_message", "read_at")]
        end
        [letter["subject"], headers, letter["sent_labels"], deliveries.sort_by(&:first)]
      end
      expected = @package.engine.start_with?("phpbb") ? 6 : 5
      if @package.engine == "mybb18" && ENV["CHECK_MAIL_RECEIPTS"] == "yes"
        # A receipt requires an individual retained copy, even on a
        # two-person letter that would usually use direct delivery.
        expected += 2
        result[:receipts] = @rows["mail_item"].flat_map do |letter|
          letter.fetch("recipients").filter_map do |copy|
            state = copy.dig("state", "receipt")
            [letter["body"], @members.fetch(copy["member"]), state, copy["read"], copy["read_at"]] if state
          end
        end.sort
        raise "Changed private receipt" unless result[:receipts].map { |body, _, state, read, _| [body, state, read] } ==
          [["Long title", 2, true], ["private", 1, false]]
      end
      expected += 1 if ENV["PRESERVE_MAIL_FILES"] == "yes" && ENV["CHECK_MAIL_FILES"] == "yes"
      if ENV["PRESERVE_GROUP_MAIL"] == "yes"
        expected += 1
        held = @rows["mail_item"].select { |letter| letter["groups"]&.any? { |group| group["retired"] } }
        raise "Changed protected group letter count" unless held.one?
        result[:group_mail] = held.first.values_at("time", "imported_until", "subject", "body", "groups")
      end
      raise "Missing private folders" unless result[:filings].size == expected
    end
    if ENV["CHECK_HISTORY"] == "yes"
      result[:history] = mapped("history") do |record|
        row = record.fetch("record")
        [row.except(*BoardMove::HistoryRecord::LINKS), @members[row["actor"]], @members[row["member"]],
          @forums[row["forum"]], @topics[row["topic"]], @posts[row["post"]]]
      end
      raise "Missing protected history" unless result[:history].size >= (ENV["CHECK_HIDDEN_FILES"] == "yes" ? 7 : 3)
    end
    if @rows.key?("profile") || ENV["CHECK_PROFILE_FIELDS"] == "yes"
      result[:profile] = mapped("profile") do |r|
        [@members.fetch(r["member"]), *r.values_at("engine", "field", "label", "value", "fingerprint", "personal")]
      end
      if ENV["CHECK_PROFILE_FIELDS"] == "yes"
        profile = result.fetch(:profile)
        raise "Missing custom profile fixture" unless profile.size == 1 && profile.first.first == "Author" &&
          profile.first[3..4] == ["Club code", "Club 2026"] && profile.first.last == false
      end
    end
    result
  end

  private

  def index(type, attribute)
    @rows.fetch(type).to_h { |row| [row.fetch("id"), row.fetch(attribute)] }
  end

  def mapped(type, &block)
    @rows.fetch(type).map(&block).sort_by { |row| JSON.generate(row) }
  end
end

raise "Supply two private fixture roots" unless ARGV.length == 2
BoardMove::ENGINES.each do |engine|
  before, after = ARGV.map { |dir| NativeFixture.new(Pathname.new(dir).realpath.join(engine), engine).summary }
  if ENV["CHECK_ACCESS_SNAPSHOT"] == "yes"
    # The second write adds a snapshot of the intermediate RubyBoard
    # export. All earlier evidence must still match, including its origin.
    original = before.fetch(:history)
    returned = after.fetch(:history)
    extra = returned - original
    raise "Missing intermediate access snapshot" unless extra.any? && extra.all? { |part| part.first["kind"] == "access_snapshot" }
    raise "Unexpected access snapshots" unless extra.map { |part| part.first["origin"] }.uniq.one?
    raise "Changed original history" unless original.all? { |item| returned.count(item) == original.count(item) }
    after[:history] = returned - extra
  end
  differences = before.keys.reject { |kind| before.fetch(kind) == after.fetch(kind) }
  raise "#{engine} changed #{differences.join(', ')}" unless differences.empty?
  puts "#{engine} matched all #{before.size} fixture comparisons across the Rails return trip"
end
