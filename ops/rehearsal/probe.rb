# Private child process of bin/rehearse-upgrade. Refuse all other paths.
require "pathname"
require "securerandom"
require "digest"
require "json"

release = Pathname.new(__dir__).join("../..").realpath
root = release.parent
data = Pathname.new(ENV.fetch("RUBYBOARD_DATA")).realpath
abort "Missing rehearsal marker." unless root.basename.to_s.start_with?("rubyboard-upgrade-") &&
  root.join(".rehearsal").read == ENV.fetch("RUBYBOARD_REHEARSAL") && data.parent == root &&
  %w[source candidate recovery fallback].include?(data.basename.to_s) &&
  ENV.fetch("RUBYBOARD_HOST") == "upgrade.example.test" && ENV["RUBYBOARD_SMTP_HOST"].nil? &&
  ENV["RUBYBOARD_DATABASE"] == "sqlite" && !ENV["RUBYBOARD_DATABASE_URL"]

ENV["RUBYBOARD_RUNTIME"] = "board"
require_relative "../../config/environment"
abort "Wrong rehearsal database." unless Rails.env.production? && Rails.root.realpath == release &&
  Member.connection_db_config.adapter == "sqlite3" &&
  File.identical?(Member.connection_db_config.database, data.join("board.sqlite3")) &&
  !ActionMailer::Base.perform_deliveries

class RecoveryProbe
  def initialize(root, name)
    @name = name
    @manifest = root.join("links.json")
    @password = Digest::SHA256.hexdigest(ENV.fetch("RUBYBOARD_REHEARSAL"))
    @origin = "https://#{ENV.fetch("RUBYBOARD_HOST")}"
  end

  def run
    upgraded = %w[candidate recovery].include?(@name)
    check(Member.connection.column_exists?(:board_settings, :maintenance_starts_at) == upgraded, "maintenance schema")
    check(Post.column_names.include?("subject") == upgraded, "individual reply subjects")
    check(Member.connection.table_exists?(:saved_searches) == upgraded, "saved search schema")
    check(Member.connection.column_exists?(:registration_settings, :daily_limit) == upgraded, "registration limit schema")
    check(Member.connection.table_exists?(:registration_counts) == upgraded, "registration counter schema")
    check(Member.connection.table_exists?(:imported_calendar_records) == upgraded, "calendar archive schema")
    check(PrivateMessage.column_names.include?("sender_removed_at") == upgraded, "sent copy removal")
    check(PrivateMessage.column_names.include?("recipient_removed_at") == upgraded, "inbox copy removal")
    opened_at = Member.connection.table_exists?(:imported_recipients) && Member.connection.column_exists?(:imported_recipients, :opened_at)
    check(opened_at == upgraded, "imported mail read timestamp schema")
    check(Member.connection.table_exists?(:imported_inbox_records) == upgraded, "private inbox archive schema")
    check(Member.connection.table_exists?(:imported_smiley_records) == upgraded, "original SMF smiley definitions")
    check(Member.connection.table_exists?(:imported_notice_records) == upgraded, "contact notice schema")
    check(Member.connection.table_exists?(:imported_reason_records) == upgraded, "imported report reasons")
    check(Member.connection.table_exists?(:report_reasons) == upgraded, "custom report reasons")
    check(Member.connection.column_exists?(:reports, :reason_label) == upgraded, "report reason snapshots")
    check(Member.connection.table_exists?(:imported_activity_records) == upgraded, "activity archive schema")
    check(Member.connection.table_exists?(:imported_help_records) == upgraded, "imported help schema")
    check(Member.connection.table_exists?(:forum_rules) == upgraded, "forum rule schema")
    check(Member.connection.table_exists?(:forum_mutes) == upgraded, "mute schema")
    check(Member.connection.table_exists?(:forum_bans) == upgraded, "forum ban schema")
    check(Member.connection.table_exists?(:mail_budgets) == upgraded, "mail budget schema")
    check(Member.connection.table_exists?(:spam_settings) == upgraded, "spam protection schema")
    check(Member.connection.column_exists?(:members, :password_recovery_digests) == upgraded, "password recovery schema")
    check(Member.connection.column_exists?(:members, :receive_private_messages) == upgraded, "inbox preference schema")
    ReadingPreferences::ALERT_FIELDS.each_value do |field|
      check(Member.connection.column_exists?(:members, field) == upgraded, "board alert schema")
    end
    %i[imported_ranks imported_rank_holders].each do |table|
      check(Member.connection.table_exists?(table) == upgraded, "rank review schema #{table}")
    end
    %i[forum_artworks forum_artwork_variants forum_artwork_links].each do |table|
      check(Member.connection.table_exists?(table) == upgraded, "artwork schema #{table}")
    end
    check(Member.connection.table_exists?(:member_contacts) == upgraded, "private contact schema")
    check(Member.connection.table_exists?(:imported_site_settings) == upgraded, "imported board settings schema")
    folders = Member.connection.table_exists?(:imported_mail_folders) && Member.connection.column_exists?(:imported_mail_folders, :declared)
    check(folders == upgraded, "private folder schema")
    archived = Member.connection.table_exists?(:imported_profile_values) && Member.connection.column_exists?(:imported_profile_values, :archived)
    check(archived == upgraded, "archived profile schema")
    check(Member.connection.table_exists?(:legacy_aliases) == upgraded, "old discussion addresses schema")
    display = Member.connection.table_exists?(:archive_identities) && Member.connection.column_exists?(:archive_identities, :display_settings)
    check(display == upgraded, "imported reading preferences schema")
    check(Member.connection.column_exists?(:members, :closed_at) == upgraded, "account closure schema")
    check(!Member.connection_pool.migration_context.needs_migration?, "migration history")
    check(Member.connection.column_exists?(:topics, :view_count) == upgraded, "topic view counter schema")
    %i[post_images post_attachments].each do |table|
      %i[download_count source_file].each do |column|
        present = Member.connection.table_exists?(table) && Member.connection.column_exists?(table, column)
        check(present == upgraded, "#{table}.#{column} schema")
      end
    end
    seed if @name == "source"
    @links = JSON.parse(@manifest.read)
    check(Member.find_by!(name: "Banned").suspended?, "suspension")
    check(PrivateMessage.sole.body == "Keep the original reel", "encrypted conversation")
    if %w[recovery fallback].include?(@name)
      check(Session.none? && Invitation.none? && OwnerSetup.none?, "access revoked")
      check(AlertMail.sole.frequency == "off" && !AlertMail.sole.due_at, "mail paused")
      check(Member.where.not(reset_nonce: nil).none?, "password resets revoked")
    else
      check(AlertMail.sole.frequency == "daily", "saved notification setting")
    end

    check(Post.count == (@name == "recovery" ? 24 : 23), "post count")
    check(Post.exists?(body: "Only after the upgrade") == (@name == "recovery"), "write boundary")
    guest = visitor
    get(guest, "/up")
    follow_post(guest, "public")
    check_restricted(guest)
    check_restricted(visitor("Visitor"))
    reader = visitor("Archivist")
    follow_post(reader, "private")
    check(get(reader, "/search?q=VioletArchive").body.include?(@links.fetch("private_post")), "private search")
    check(get(reader, "/messages").body.include?("Keep the original reel"), "private message")
    check(get(reader, @links.fetch("image")).media_type == "image/jpeg", "image type")
    check(Digest::SHA256.hexdigest(reader.response.body.b) == @links.fetch("sha256"), "photo digest")

    original = Base64.strict_decode64("R0lGODlhDgAOAIAAAEdwTAAAACH/C05FVFNDQVBFMi4wAwEAAAAh+QQFAAAAACwAAAAADgAOAAACDIyPqcvtD6OctNqrCgA7")
    details = { "filename" => "Private old reel.txt", "uploaded" => 1_003_000_000, "comment" => "Box 13" }
    if @name == "candidate"
      check(PostImage.sole.source_file.nil? && PostImage.sole.download_count.zero?, "baseline photo has no invented upload details")
      PostAttachment.hold!(PostImage.sole.post, "Recording.txt", "Keep this tape".b, source_file: details, download_count: 7)
      check(!PostAttachment.sole.source_file_before_type_cast.include?(details.fetch("filename")), "upload details encrypted")
      check(Topic.find(@links.fetch("public_topic_id")).view_count.positive?, "page visit counted after upgrade")
      ImportedNoticeRecord.import!(notice_row, source: "club")
      imported_reason = ImportedReasonRecord.import!(reason_row, source: "club")
      ReportReason.create!(label: "Duplicate listing", position: 5, require_details: true, enabled: true,
        imported_reason_record: imported_reason)
      check_report_reasons
      activity_rows.each { |row| ImportedActivityRecord.import!(row, source: "club") }
      check(ImportedActivityRecord.order(:origin_id).map(&:transfer_row) == activity_rows, "activity archive writable")
      ImportedCalendarRecord.import!({ "type" => "calendar_record", "engine" => "smf21", "catalog" => "ad" * 16,
        "kind" => "holiday", "id" => 16, "fields" => { "event_date" => "1004-02-29", "title" => "Club day" } },
        source: "club")
      ImportedHelpRecord.import!({ "type" => "help_record", "engine" => "mybb18", "catalog" => "f0" * 16,
        "kind" => "section", "id" => 7, "language_pack" => false,
        "fields" => { "name" => "Private help", "description" => "<i>Prints</i>", "enabled" => 0, "disporder" => 1,
          "usetranslation" => 0 } }, source: "club")
      rule = ForumRule.for_new_rule(Topic.find(@links.fetch("public_topic_id")).forum)
      wording = { "mode" => "inline", "title" => "Darkroom", "body" => "Label each print.", "link" => "" }
      rule.prepare!(wording)
      rule.publish!
      rule.prepare!(wording.merge("body" => "Unpublished rule correction"))
      image = BoardMove::ArtworkImage.new(original)
      icon = ForumArtwork.create!(source: "club", original_id: 8, label: "Film", kind: "icon", codes: [],
        position: 0, visible: true, picker_row: 0, original: original, preview: image.png)
      ForumArtworkLink.create!(forum_artwork: icon, topic_id: @links.fetch("public_topic_id"))
      check(ForumArtwork.published.none?, "artwork starts hidden")
      icon.set_published!(true)
      check(get(guest, "/artwork/#{icon.id}").body.b == image.png, "published artwork")
      archivist = Member.find_by!(name: "Archivist")
      check(archivist.accepts_private_messages?, "existing local inbox still accepts messages")
      check(archivist.alert_choices.values.all?, "pre-upgrade board alerts preserved")
      archivist.update!(receive_private_messages: false, alert_on_reply: false, alert_on_new_topic: false)
      record = ImportedInboxRecord.import!(inbox_row(archivist), source: "club", member_id: archivist.id, peer_id: nil)
      check(get(reader, "/messages/earlier-settings/#{record.id}").body.include?("Camera swaps"), "private inbox rule")
      ImportedMailFolder.create!(member: archivist, declared: true, name: "Print orders")
      MemberContact.add!(archivist, Member.find_by!(name: "Visitor").id)
      SavedSearch.store!(archivist, "Reels", PostSearch.new(archivist, q: "VioletArchive"))
      ForumMute.create!(member: archivist, forum: Topic.find(@links.fetch("public_topic_id")).forum)
      BoardSetting.current.update!(maintenance_starts_at: 1.day.from_now, maintenance_ends_at: 2.days.from_now)
      theme = BoardExtension.install!(BoardExtension.sample("vinyl"))
      theme.switch!(true)
      check(theme.theme_images.count == 3, "illustrated theme installed")
      BoardExtension.install!(BoardExtension.sample("recent-topics")).switch!(true)
      RegistrationSetting.configure!("approval", daily_limit: 5)
      RegistrationCount.create!(day: Date.new(2026, 12, 18), registrations: 3)
      SpamSetting.current.update!(signup_attempts: 9, domains: "spam.example")
      SpamActivity.record!("registration", "honeypot")
      archivist.issue_password_recovery_codes!
      imported = Member.create!(name: "ArchiveTrial", suspended_at: Time.current)
      ImportReference.create!(source: "club", kind: "author", original_id: 17, original_name: imported.name, local_id: imported.id)
      LegacyAlias.create!(source: "earlier", batch: "club", original_id: 91, kind: "topic", local_id: @links.fetch("public_topic_id"))
      ImportedSiteSetting.create!(source: "club", engine: "phpbb33", fields: { "name" => "Darkroom", "zone" => "Europe/Madrid" })
      ImportedProfileValue.create!(member: imported, archived: true, personal: false, engine: "smf21", field: "negative",
        label: "Film reference", value: "APS-196", fingerprint: "a" * 64)
      identity = ArchiveIdentity.create!(member: imported, status: "active")
      title = ImportedRank.create!(source: "club", original_id: 8, label: "Photographer")
      title.holders.create!(member: imported)
      identity.issue!(Member.find_by!(name: "Keeper"), @password)
      check(identity.claim_digest.present? && identity.claim_expires_at.future?, "pending account claim")
      closed = Member.create!(name: "ClosedTrial", password: @password, email_less_status: "active")
      AccountClosure.reapply!(closed, confirmation: closed.name)
      check(archivist.reload.password_recovery_digests.size == 8 && closed.closed?, "member lifecycle writable")
      MailBudget.reserve!(2)
      check(MailBudget.used == 2, "new budget writable")
      Topic.find(@links.fetch("public_topic_id")).posts.create!(
        member: Member.find_by!(name: "Archivist"), body: "Only after the upgrade", subject: "DarkroomFlashes")
    elsif @name == "recovery"
      file = PostAttachment.held.sole
      check(file.verified_bytes == "Keep this tape".b && file.download_count == 7 && file.source_file == details,
        "held document, download total and private source details recovered")
      page = get(reader, @links.fetch("private_page").split("#").first).body
      check(!page.include?(details.fetch("filename")) && !page.include?(file.name), "protected upload remains private after recovery")
      archivist = Member.find_by!(name: "Archivist")
      check_report_reasons
      check(ImportedInboxRecord.sole.transfer_row == inbox_row(archivist), "private inbox rule recovered")
      check(ImportedNoticeRecord.sole.transfer_row == notice_row, "original contact notice recovered")
      check(ImportedActivityRecord.order(:origin_id).map(&:transfer_row) == activity_rows, "original activity history recovered")
      holiday = ImportedCalendarRecord.sole
      check(holiday.fields == { "event_date" => "1004-02-29", "title" => "Club day" }, "annual holiday recovered")
      restored_help = ImportedHelpRecord.sole
      check(restored_help.fields.fetch("description") == "<i>Prints</i>" && restored_help.origin_id == 7, "help archive recovered")
      rules = ForumRule.sole
      check(rules.prepared_presentation.fetch("body") == "Unpublished rule correction", "private draft recovered")
      page = get(guest, @links.fetch("public_page").split("#").first).body
      check(page.include?("Label each print.") && !page.include?("Unpublished rule correction"), "rule audience after recovery")
      check(PostSearch.new(archivist, q: "DarkroomFlashes").posts.sole.body == "Only after the upgrade",
        "recovered reply searchable by its own subject")
      check(!archivist.accepts_private_messages?, "inbox opt-out recovered")
      check(archivist.alert_choices == { "mention" => true, "reply" => false, "new_topic" => false },
        "alert preferences recovered independently of email")
      value = ImportedProfileValue.where(archived: true).sole
      check(!value.personal? && value.value == "APS-196" && value.member.name == "ArchiveTrial", "archived field recovered")
      address = LegacyAlias.resolve!(source: "earlier", kind: "topic", original_id: 91)
      check(address.local_id == @links.fetch("public_topic_id"), "earlier discussion address recovered")
      snapshot = ImportedSiteSetting.sole
      check(snapshot.readonly? && snapshot.fields["name"] == "Darkroom" && snapshot.proposals["time_zone"] == "Madrid",
        "original board settings recovered")
      folder = ImportedMailFolder.visible_to(archivist).sole
      check(folder.name == "Print orders" && folder.declared? && folder.filings.none?, "empty private folder recovered")
      icon = ForumArtwork.published.sole
      check(icon.original == original && icon.links.sole.topic_id == @links.fetch("public_topic_id"), "encrypted artwork recovered")
      check(get(guest, "/artwork/#{icon.id}").body.b == icon.preview, "visible artwork recovered")
      contact = MemberContact.sole
      check(contact.member == archivist && contact.peer.name == "Visitor", "private contact recovered")
      check(SavedSearch.available_to(archivist).sole.filters[:q] == "VioletArchive", "decrypted saved search")
      check(ForumMute.sole.member == archivist, "forum mute recovered")
      check(BoardSetting.current.maintenance_starts_at.future? && !BoardSetting.current.read_only?, "future maintenance recovered")
      check(RegistrationSetting.current == "closed", "signups paused after restore")
      homepage = get(guest, "/").body
      check(homepage.include?('data-skin="journal"') && homepage.include?("Latest discussions"), "theme and plugin restored")
      theme = BoardExtension.enabled.themes.sole
      banner = theme.theme_images.find_by!(slot: "banner")
      picture = get(guest, "/board-theme/#{theme.id}/art/banner/#{banner.digest}")
      check(picture.media_type == "image/jpeg" && Digest::SHA256.hexdigest(picture.body.b) == banner.digest,
        "public theme artwork recovered byte for byte")
      check(RegistrationSetting.daily_limit == 5 && RegistrationCount.sole.registrations == 3, "signup limits recovered")
      check(MailBudget.sole.attempts == 2, "new budget recovered")
      check(SpamSetting.current.signup_attempts == 9 && SpamActivity.recent.sum(:total) == 1, "spam controls recovered")
      check(archivist.password_recovery_digests.empty?, "password recovery codes revoked")
      pending_title = ImportedRankHolder.sole
      check(pending_title.imported_rank.label == "Photographer" && pending_title.member.name == "ArchiveTrial" &&
        pending_title.member.rank_id.nil?, "unapproved title recovered")
      identity = ArchiveIdentity.pending.sole
      check(identity.eligible? && !identity.claim_digest && !identity.claim_expires_at, "pending account claim revoked")
      closed = Member.find_by!(name: "ClosedTrial")
      check(closed.closed? && !closed.login_allowed? && !Member.directory.exists?(closed.id), "closure recovered")
    end
  end

  private

  def inbox_row(member)
    { "type" => "inbox_record", "kind" => "rule", "catalog" => "d" * 32, "engine" => "smf21",
      "origin_id" => 5, "member" => member.id, "fields" => { "rule_name" => "Camera swaps",
        "is_or" => 1, "delete_pm" => 0, "criteria" => "[]", "actions" => "[]" } }
  end

  def notice_row
    { "type" => "notice_record", "engine" => "phpbb33", "catalog" => "bf" * 16, "kind" => "notice", "id" => 1,
      "fields" => { "text" => "<t>Ask a volunteer</t>", "uid" => "", "bitfield" => "", "flags" => "7", "enabled" => 0 } }
  end

  def reason_row
    { "type" => "reason_record", "engine" => "mybb18", "catalog" => "ce" * 16, "kind" => "reason", "id" => 22,
      "fields" => { "title" => "Duplicate advert", "appliesto" => "post", "extra" => 1, "disporder" => 7 } }
  end

  def check_report_reasons
    reason = ReportReason.available.sole
    check(reason.label == "Duplicate listing" && reason.require_details? && reason.position == 5, "custom report choice")
    check(reason.imported_reason_record.transfer_row == reason_row, "original reason recovered")
  end

  def activity_rows
    ["0000-00-00", "2020-02-29"].each_with_index.map do |date, index|
      { "type" => "activity_record", "engine" => "smf21", "catalog" => "ac" * 16, "kind" => "daily", "id" => index + 1,
        "fields" => { "date" => date, "hits" => index.zero? ? 0 : 210, "topics" => 1, "posts" => 2, "registers" => 3, "most_on" => 4 } }
    end
  end

  def seed
    check(Member.none? && OwnerSetup.count == 1, "fresh installation")
    OwnerSetup.install!(token: OwnerSetup.issue!, owner_name: "Keeper", password: @password,
      password_confirmation: @password, board_name: "Tape club", tagline: "Restoration")
    reader, visitor, banned = %w[Archivist Visitor Banned].map do |name|
      Member.create!(name: name, email: "#{name.downcase}@example.test", verified_at: Time.current, password: @password)
    end
    banned.update!(suspended_at: Time.current)
    group = Group.create!(name: "Archivists")
    group.members << reader
    restricted = Category.first.forums.create!(name: "Vault", access_mode: "groups")
    restricted.forum_grants.create!(audience: "group", group: group, can_view: true, can_read: true, can_edit: true)
    public_topic = Forum.first.start_topic(reader, "Tape deck", "Opening the case")
    20.times { |i| public_topic.posts.create!(member: reader, body: "Test signal #{i + 1}") }
    secret = restricted.start_topic(reader, "Restoration notes", "Shelf inventory")
    entry = secret.posts.create!(member: reader, body: "VioletArchive")
    File.open(Rails.root.join("test/fixtures/files/landscape.png"), "rb") do |file|
      upload = ActionDispatch::Http::UploadedFile.new(tempfile: file, filename: "sample.png", type: "image/png")
      # The baseline has no spam settings. Seed the historical record
      # directly after validation and conversion, like the old mail below.
      photo = PostImage.prepare!(reader, upload, "A view across the valley")
      photo.post = entry
      photo.save!
    end
    photo = PostImage.sole
    # Seed mail that predates the recipient switch. Today's delivery
    # service requires the current schema, including the privacy setting.
    PrivateMessage.create!(sender: visitor, recipient: reader, body: "Keep the original reel", submission_key: SecureRandom.hex(16))
    AlertMail.new(member: reader).reset_delivery("daily")
    reader.issue_recovery_token!
    Invitation.create!(email: "pending@example.test", token_digest: SecureRandom.hex(32), expires_at: 1.day.from_now)
    @manifest.write(JSON.generate(
      public_topic_id: public_topic.id, public_post: "/posts/#{public_topic.posts.last.id}",
      public_page: "/topics/#{public_topic.id}?page=3#post-#{public_topic.posts.last.id}",
      private_post: "/posts/#{entry.id}", private_page: "/topics/#{secret.id}?page=1#post-#{entry.id}",
      image: "/posts/#{entry.id}/images/#{photo.id}", sha256: Digest::SHA256.hexdigest(photo.jpeg)))
  end

  def visitor(name = nil)
    client = ActionDispatch::Integration::Session.new(Rails.application)
    client.https!
    client.host! ENV.fetch("RUBYBOARD_HOST")
    if name
      page = Nokogiri::HTML5(get(client, "/session/new").body)
      csrf = page.at_css('meta[name="csrf-token"]')["content"]
      client.post("/session", params: { email: name, password: @password, authenticity_token: csrf },
        headers: { "Origin" => @origin })
      check(client.response.status == 303 && client.response.location == "#{@origin}/", "sign-in")
    end
    client
  end

  def follow_post(client, key)
    url = @links.fetch("#{key}_page")
    redirect = get(client, @links.fetch("#{key}_post"), 302)
    check(redirect.location == @origin + url, "permanent post link")
    path, anchor = url.split("#")
    body = Nokogiri::HTML5(get(client, path).body).at_css("article##{anchor} .body")
    check(body&.text == (key == "public" ? "Test signal 20" : "VioletArchive"), "post text and anchor")
  end

  def check_restricted(client)
    get(client, @links.fetch("private_post"), 404)
    get(client, @links.fetch("private_page").split("#").first, 404)
    get(client, @links.fetch("image"), 404)
    check(!get(client, "/search?q=VioletArchive").body.include?(@links.fetch("private_post")), "search restriction")
  end

  def get(client, path, status = 200)
    client.get(path)
    error = client.request.env["action_dispatch.exception"] if client.response.status >= 500
    detail = " (#{error.class}: #{error.message.lines.first.strip})" if error
    check(client.response.status == status, "#{path} expected #{status}, got #{client.response.status}#{detail}")
    client.response
  end

  def check(condition, label)
    raise "#{@name} failed: #{label}" unless condition
  end
end

RecoveryProbe.new(root, data.basename.to_s).run
