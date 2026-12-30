require "test_helper"

class PersonalExportsTest < ActionDispatch::IntegrationTest
  setup do
    @reader = create_member
    @peer = create_member(name: "neighbour")
    @forum = Forum.create!(category: Category.create!(name: "Club"), name: "Discussion")
    @topic = @forum.start_topic(@reader, "Trip", "First post ☀")
  end

  test "a session and current password are both necessary and the account cannot be chosen" do
    get personal_export_path
    assert_redirected_to new_session_path
    post personal_export_path
    assert_redirected_to new_session_path
    sign_in(@reader)
    get edit_profile_path
    assert_select "a[href=?]", personal_export_path, minimum: 1
    get personal_export_path
    assert_response :ok
    post personal_export_path, params: { current_password: "invalid" }
    assert_response :unprocessable_content
    assert_no_match "application/zip", response.media_type
    assert_equal @reader.email, JSON.parse(download.fetch("profile.json"))["email"]
  end

  test "a read-only board still exports the member's writing, media and reading preferences" do
    sign_in(@reader)
    @reader.update!(reset_nonce: "secret-nonce")
    post = @topic.posts.first
    post.update_column(:subject, "Winter crossing")
    @topic.posts.create!(member: @peer, body: "other content", subject: "Peer heading")
    @reader.mark_read(@topic, @topic.posts.last.id)
    TopicFollow.create!(member: @reader, topic: @topic, kind: "bookmark")
    Draft.create!(member: @reader, destination: @topic, body: "unsent words", version: "draft-ver", submission_key: "draft-key")
    avatar = Avatar.create!(member: @reader, jpeg_data: "picture")
    photo = PostImage.create!(member: @reader, post: post, jpeg: "image", alt_text: "On the road")
    BoardSetting.create!(read_only: true)
    data = download
    assert_equal avatar.jpeg_data, data.fetch("avatar.jpg")
    assert_equal "image", data.fetch("photos/#{photo.id}.jpg")
    writing = data.fetch("My writing.txt")
    assert_includes writing, "First post ☀"
    assert_includes writing, "Winter crossing"
    rows = archive_rows(data)
    assert_equal "Winter crossing", rows.find { |row| row["type"] == "post" }.fetch("subject")
    refute_includes data.values.join, "Peer heading"
    assert_includes rows.pluck("kind"), "bookmark"
    assert_includes rows.pluck("body"), "unsent words"
    refute_match(/secret-nonce|password_digest|submission_key|draft-key|other content/, data.values.join)
  end

  test "only the member's retained messages appear in their archive" do
    sign_in(@reader)
    PrivateMessage.create!(sender: @reader, recipient: @peer, body: "sent", submission_key: SecureRandom.hex(16))
    PrivateMessage.create!(sender: @peer, recipient: @reader, body: "inbox", submission_key: SecureRandom.hex(16))
    PrivateMessage.create!(sender: @peer, recipient: @reader, body: "expired", submission_key: SecureRandom.hex(16), created_at: 181.days.ago)
    PrivateMessage.create!(sender: @peer, recipient: create_member(name: "third"), body: "unrelated", submission_key: SecureRandom.hex(16))
    archive = download
    messages = archive_rows(archive).select { |row| row["type"] == "message" }
    assert_equal %w[sent inbox], messages.pluck("body")
    refute_match(/unrelated|expired"|neighbour@|submission_key|password_digest/, archive.values.join)
  end

  test "email-less users can retrieve their copy without opening removed or revoked discussions" do
    @reader.update!(email: nil, verified_at: nil, email_less_status: "active")
    post session_path, params: { email: @reader.name, password: "correct horse battery staple" }
    hidden = @forum.start_topic(@reader, "Removed", "withdrawn")
    hidden.posts.first.update_column(:removed_at, Time.current)
    secret = Forum.create!(category: @forum.category, name: "Secret", access_mode: "staff")
    private_topic = secret.start_topic(@reader, "Off limits", "restricted words")
    TopicFollow.create!(member: @reader, topic: private_topic, kind: "bookmark")
    Draft.create!(member: @reader, destination: private_topic, body: "restricted draft", version: "v", submission_key: "k")
    PostImage.create!(member: @reader, post: private_topic.posts.first, jpeg: "missing", alt_text: "unavailable")
    data = download
    assert_includes data.fetch("My writing.txt"), "First post"
    refute_match(/withdrawn|restricted|Off limits|missing|unavailable/, data.values.join)
  end

  test "the offline reader quotes message text and uses only the included local photos" do
    sign_in(@reader)
    literal = '</div><a href="https://example.test/">a link</a> <script>hi</script> & local'
    post = @topic.posts.first
    post.update_column(:body, literal)
    @topic.update!(title: "<em>Route</em>")
    photo = PostImage.create!(member: @reader, post: post, jpeg: "local", alt_text: 'View "south" <&>')
    PostImage.create!(member: @peer, post: post, jpeg: "excluded", alt_text: "Unrelated photograph")
    data = download
    doc = Nokogiri::HTML5(data.fetch("index.html"))
    assert_equal literal, doc.at_css("article .text").text
    assert_includes doc.at_css("article h3").text, "<em>Route</em>"
    assert_empty doc.css("script,iframe,video,object,form,embed,base,em,[onclick],[onload],meta[http-equiv=refresh]")
    assert_includes doc.at_css('meta[http-equiv="Content-Security-Policy"]')["content"], "default-src 'none'"
    assert_equal ["photos/#{photo.id}.jpg"], doc.css("img").map { |img| img["src"] }
    assert_equal photo.alt_text, doc.at_css("img")["alt"]
    assert_not_includes data.fetch("index.html"), "Unrelated photograph"
    doc.css("a").each do |link|
      filename, id = link["href"].split("#")
      archive_path = filename.blank? ? "index.html" : CGI.unescape(filename)
      assert data.key?(archive_path), archive_path
      assert doc.at_css("##{id}") if id
    end
  end

  test "a stale login cannot generate an archive" do
    login = @reader.sessions.create!(token_digest: "digest", user_agent: "Firefox", last_seen_at: Time.current)
    login.destroy!
    assert_raises(PersonalArchive::SignedOut) { PersonalArchive.new(@reader).build(login: login) }
  end

  test "message participants are stable and each download reveals only its own received read times" do
    read_at = 2.hours.ago.change(usec: 123456)
    sent = PrivateMessage.create!(sender: @reader, recipient: @peer, body: "Received by peer",
      submission_key: SecureRandom.hex(16), read_at: read_at)
    received = PrivateMessage.create!(sender: @peer, recipient: @reader, body: "Received by reader",
      submission_key: SecureRandom.hex(16), read_at: read_at + 1.minute)
    unread = PrivateMessage.create!(sender: @peer, recipient: @reader, body: "Unread by reader",
      submission_key: SecureRandom.hex(16))
    ConversationArchive.create!(member: @reader, peer: @peer)
    ConversationIgnore.create!(member: @reader, peer: @peer)

    sign_in(@reader)
    rows = download_rows
    messages = rows.select { |row| row["type"] == "message" }.index_by { |row| row.fetch("id") }
    assert_equal [@reader.id, @peer.id], messages.fetch(sent.id).values_at("from_id", "to_id")
    assert_equal [@peer.id, @reader.id], messages.fetch(received.id).values_at("from_id", "to_id")
    refute messages.fetch(sent.id).key?("read_at")
    assert_equal received.read_at.utc.iso8601(6), messages.fetch(received.id).fetch("read_at")
    assert_nil messages.fetch(unread.id).fetch("read_at")
    assert_equal [@peer.id], rows.select { |row| row["type"] == "conversation_archive" }.pluck("peer_id")
    assert_equal [@peer.id], rows.select { |row| row["type"] == "conversation_ignore" }.pluck("peer_id")

    delete session_path
    sign_in(@peer)
    rows = download_rows
    messages = rows.select { |row| row["type"] == "message" }.index_by { |row| row.fetch("id") }
    assert_equal sent.read_at.utc.iso8601(6), messages.fetch(sent.id).fetch("read_at")
    refute messages.fetch(received.id).key?("read_at")
    refute messages.fetch(unread.id).key?("read_at")
    refute_includes rows.pluck("type"), "conversation_archive"
    refute_includes rows.pluck("type"), "conversation_ignore"
  end

  test "submission receipts keep member-visible status while revoked details and other members stay private" do
    owner = create_member(name: "Owner", role: "owner")
    secret = @forum.category.forums.create!(name: "Private workshop")
    pending = PostReview.create!(member: @reader, forum: secret, submission_key: SecureRandom.uuid,
      payload: { title: "Hidden title", body: "Hidden submission text" }.to_json, spam_signal: "private signal")
    declined = PostReview.create!(member: @reader, forum: @forum, submission_key: SecureRandom.uuid,
      decision: "declined", reason: "Visible review reason", reviewer: owner)
    hidden = PostReview.create!(member: @reader, forum: secret, submission_key: SecureRandom.uuid,
      decision: "declined", reason: "Private review reason", reviewer: owner)
    approved = PostReview.create!(member: @reader, forum: @forum, submission_key: SecureRandom.uuid,
      decision: "approved", reason: "Approved", reviewer: owner, post_id: @topic.posts.first.id)
    withdrawn = PostReview.create!(member: @reader, forum: @forum, submission_key: SecureRandom.uuid,
      decision: "withdrawn")
    PostReview.create!(member: @peer, forum: @forum, submission_key: SecureRandom.uuid,
      payload: { body: "Another member's submission" }.to_json)

    sign_in(@reader)
    rows = download_rows
    receipts = rows.select { |row| row["type"] == "submission_receipt" }.index_by { |row| row.fetch("id") }
    assert_equal [pending.id, declined.id, hidden.id, approved.id, withdrawn.id].sort, receipts.keys.sort
    assert_equal "pending", receipts.fetch(pending.id)["status"]
    assert_equal "declined", receipts.fetch(declined.id)["status"]
    assert_equal "Visible review reason", receipts.fetch(declined.id)["reason"]
    assert_equal "Private review reason", receipts.fetch(hidden.id)["reason"]
    assert_equal ["approved", @topic.posts.first.id], receipts.fetch(approved.id).values_at("status", "post_id")
    assert_equal "withdrawn", receipts.fetch(withdrawn.id)["status"]
    assert_equal pending.created_at.utc.iso8601(6), receipts.fetch(pending.id)["created_at"]
    payload = rows.find { |row| row["type"] == "pending" }
    assert_equal pending.id, payload.fetch("id")
    assert_equal "Hidden submission text", payload.dig("submission", "body")
    refute_match(/reviewer_id|submission_key|private signal|Another member's submission/, rows.to_json)

    secret.update!(access_mode: "staff")
    @topic.posts.first.update_column(:removed_at, Time.current)
    rows = download_rows
    receipts = rows.select { |row| row["type"] == "submission_receipt" }.index_by { |row| row.fetch("id") }
    assert_equal "pending", receipts.fetch(pending.id)["status"]
    assert_equal "declined", receipts.fetch(hidden.id)["status"]
    [pending, hidden].each do |review|
      assert_equal %w[created_at id status type], receipts.fetch(review.id).keys.sort
    end
    refute receipts.fetch(approved.id).key?("post_id")
    refute_includes rows.pluck("type"), "pending"
    refute_match(/Private workshop|Hidden title|Hidden submission text|Private review reason/, rows.to_json)
    assert_equal "Visible review reason", receipts.fetch(declined.id)["reason"]

    pending.withdraw!(@reader)
    receipt = download_rows.find { |row| row["type"] == "submission_receipt" && row["id"] == pending.id }
    assert_equal "withdrawn", receipt["status"]
    assert_equal %w[created_at id status type], receipt.keys.sort
  end

  test "personal activity stays scoped and chat retention is enforced" do
    sign_in(@reader)
    room = BoardExtension.install!(BoardExtension.sample("live-chat"))
    room.switch!(true)
    room.chat_lines.create!(member: @reader, body: "own words")
    room.chat_lines.create!(member: @reader, body: "aged out", created_at: 25.hours.ago)
    room.chat_lines.create!(member: @peer, body: "peer words")
    poll = Poll.create!(topic: @topic, member: @reader, question: "Venue?", options: %w[Park Cafe])
    poll.votes.create!(member: @reader, choice: 1)
    poll.votes.create!(member: @peer, choice: 2)
    SavedSearch.create!(member: @reader, name: "A search", criteria: { q: "Park" }.to_json)
    MessageBlock.create!(member: @reader, blocked: @peer)
    ForumMute.create!(member: @reader, forum: @forum)
    rows = download_rows.group_by { |row| row.fetch("type") }
    assert_equal ["own words"], rows.fetch("chat").pluck("body")
    assert_equal [1], rows.fetch("vote").pluck("choice")
    assert_equal "Park", rows.fetch("search").sole.dig("filters", "q")
    assert_equal [@peer.id], rows.fetch("block").pluck("blocked_id")
    assert_equal [@forum.id], rows.fetch("mute").pluck("forum_id")
    assert_match(/Z\z/, rows.fetch("post").sole.fetch("created_at"))
  end

  test "preference IDs have current display names even when the conversation has expired" do
    PrivateMessage.create!(sender: @peer, recipient: @reader, body: "Expired private words",
      submission_key: SecureRandom.hex(16), created_at: 181.days.ago)
    preferences = {
      "block" => [MessageBlock, :blocked_id], "ignored_member" => [MemberIgnore, :ignored_id],
      "conversation_archive" => [ConversationArchive, :peer_id], "conversation_ignore" => [ConversationIgnore, :peer_id]
    }
    outsider = create_member(name: "OtherMailbox")
    pending = create_member(name: "NoPublicProfile", verified_at: nil)
    preferences.each_value do |model, key|
      model.create!(member: @reader, key => @peer.id)
      model.create!(member: @reader, key => pending.id)
      model.create!(member: outsider, key => @reader.id)
    end
    @peer.update!(name: "RenamedPeer")
    sign_in @reader
    archive = download
    rows = archive_rows(archive).group_by { |row| row.fetch("type") }
    refute rows.key?("message")
    preferences.each do |kind, (_, key)|
      people = rows.fetch(kind).index_by { |row| row.fetch(key.to_s) }
      assert_equal [@peer.id, pending.id].sort, people.keys.sort
      assert_equal @peer.name, people.fetch(@peer.id).fetch("name")
      assert_equal ["created_at", key.to_s, "name", "type"].sort, people.fetch(@peer.id).keys.sort
      refute people.fetch(pending.id).key?("name")
    end
    refute_match(/NoPublicProfile|OtherMailbox|Expired private words|neighbour@/, archive.values.join)
  end

  test "posting restrictions expose only the member's current readable forum notices" do
    owner = create_member(name: "PrivateModerator", role: "owner")
    impose = lambda do |name, member: @reader, expires_at: nil, lifted_at: nil|
      forum = @forum.category.forums.create!(name: name)
      entry = forum.start_topic(member, "Topic", "Text").posts.first
      event = ModerationEvent.record!(actor: owner, action: :forum_ban, target: entry,
        forum: forum, reason: "Private decision notes")
      ForumBan.create!(member: member, forum: forum, moderation_event: event, expires_at: expires_at, lifted_at: lifted_at)
    end
    temporary = impose.call("Workshop", expires_at: 1.day.from_now)
    permanent = impose.call("Market")
    impose.call("Old limit", expires_at: 1.hour.ago)
    impose.call("Lifted limit", lifted_at: 1.minute.ago)
    impose.call("Peer limit", member: @peer)
    impose.call("Secret limit").forum.update!(access_mode: "staff")

    sign_in @reader
    archive = download
    rows = archive_rows(archive)
    restrictions = rows.select { |row| row["type"] == "forum_ban" }
    assert_equal [
      { "type" => "forum_ban", "forum_id" => temporary.forum_id, "name" => "Workshop",
        "expires_at" => temporary.expires_at.utc.iso8601(6) },
      { "type" => "forum_ban", "forum_id" => permanent.forum_id, "name" => "Market", "expires_at" => nil }
    ], restrictions
    refute_match(/Secret limit|Peer limit|PrivateModerator|Private decision notes|moderation_event_id/, archive.values.join)
    assert_includes archive.fetch("Start here.txt"), "forum_ban"
    travel_to temporary.expires_at, with_usec: true do
      assert_equal [permanent.forum_id], download_rows.select { |row| row["type"] == "forum_ban" }.pluck("forum_id")
    end
  end

  test "reading records identify current destinations without copying other members' writing" do
    forum = @forum.category.forums.create!(name: "Old room")
    topic = forum.start_topic(@peer, "Old discussion", "Another member's first post")
    post = topic.posts.first
    @reader.mark_read(topic, post.id)
    ForumMute.create!(member: @reader, forum: forum)
    alert = Alert.create!(member: @reader, post: post, reason: "mention", read_at: 5.minutes.ago)
    @peer.mark_read(@topic, @topic.posts.first.id)
    ForumMute.create!(member: @peer, forum: @forum)
    Alert.create!(member: @peer, post: @topic.posts.first, reason: "reply")
    forum.update!(name: "Taller de fotografía")
    topic.update!(title: "Lenses for travel")

    sign_in @reader
    rows = download_rows.group_by { |row| row.fetch("type") }
    assert_equal({ "type" => "mute", "forum_id" => forum.id, "name" => forum.name }, rows.fetch("mute").sole)
    assert_equal({ "type" => "read", "topic_id" => topic.id, "post_id" => post.id, "title" => topic.title },
      rows.fetch("read").sole)
    assert_equal({ "type" => "alert", "post_id" => post.id, "reason" => "mention",
      "created_at" => alert.created_at.utc.iso8601(6), "read_at" => alert.read_at.utc.iso8601(6),
      "topic_id" => topic.id, "title" => topic.title }, rows.fetch("alert").sole)
    refute_includes rows.to_json, post.body

    post.update_column(:removed_at, Time.current)
    hidden = download_rows
    assert_empty hidden.pluck("type") & %w[read alert]
    refute_includes hidden.to_json, topic.title
    assert_includes hidden.to_json, forum.name

    post.update_column(:removed_at, nil)
    forum.update!(access_mode: "staff")
    restricted = download_rows
    assert_empty restricted.pluck("type") & %w[mute read alert]
    refute_includes restricted.to_json, topic.title
    refute_includes restricted.to_json, forum.name
  end

  test "wrong passwords are rate limited even when a member has a session" do
    sign_in(@reader)
    6.times { post personal_export_path, params: { current_password: "invalid" } }
    assert_response :too_many_requests
    assert_equal "600", response.headers["Retry-After"]
    assert_select "details.permission-why[open]"
    assert_includes response.body, "Wait ten minutes"
    assert_select "#current_password[value]", count: 0
  end

  test "non-author votes retain one-based positions and chosen labels only while their polls are readable" do
    live_topic = @forum.start_topic(@peer, "Public vote", "Another person's post")
    live = Poll.create!(topic: live_topic, member: @peer, question: "Where next?", options: ["Unchosen venue", "Río"])
    live.votes.create!(member: @reader, choice: 2)
    live.votes.create!(member: @peer, choice: 1)
    old_topic = @forum.start_topic(@peer, "Historical vote", "Older post")
    old = Poll.create!(topic: old_topic, member: @peer, question: "Old favourites?",
      options: ["Same label", "Other person's selection", "Same label"], historical_counts: [1, 1, 1],
      historical_max_choices: 2, closed_at: Time.current)
    [1, 3].each { |choice| old.historical_votes.create!(member: @reader, choice: choice) }
    old.historical_votes.create!(member: @peer, choice: 2)
    sign_in @reader
    archive = download
    rows = archive_rows(archive)
    refute_includes rows.pluck("type"), "poll"
    vote = rows.select { |row| row["type"] == "vote" }.sole
    assert_equal [live.id, live_topic.id, "Where next?", 2, "Río"],
      vote.values_at("poll_id", "topic_id", "question", "choice", "choice_label")
    assert_equal %w[choice choice_label created_at poll_id question topic_id type], vote.keys.sort
    history = rows.select { |row| row["type"] == "historical_vote" }
    assert_equal [1, 3], history.pluck("choice").sort
    assert_equal ["Same label", "Same label"], history.pluck("choice_label")
    assert_equal ["Old favourites?"], history.pluck("question").uniq
    assert_equal [old_topic.id], history.pluck("topic_id").uniq
    history.each { |row| assert_equal %w[choice choice_label poll_id question topic_id type], row.keys.sort }
    assert_no_match(/Unchosen venue|Other person's selection|Another person's post/, archive.values.join)

    @forum.update!(access_mode: "staff")
    restricted = download
    assert_no_match(/Where next|Old favourites|Same label|Río/, restricted.values.join)
    restricted_types = archive_rows(restricted).pluck("type")
    assert_empty restricted_types & %w[vote historical_vote]
  end

  test "posts and drafts keep their current destinations even with repeated titles and empty subjects" do
    sign_in @reader
    other = @forum.category.forums.create!(name: "Archive")
    copy = other.start_topic(@reader, "Summit", "Another post")
    reply = save_draft(@topic, "Local reply")
    original = save_draft(copy, "Imported reply", subject: "Re: Route", imported: true)
    new_topic = save_draft(@forum, "Trail notes", subject: "Maps")
    @forum.update!(name: "Mountain club")
    @topic.update!(title: "Summit")

    data = download
    rows = archive_rows(data)
    posts = rows.select { |row| row["type"] == "post" }.index_by { |row| row["topic_id"] }
    assert_equal [@forum.id, "Mountain club", "Summit"], posts.fetch(@topic.id).values_at("forum_id", "forum", "title")
    assert_equal [other.id, "Archive", "Summit"], posts.fetch(copy.id).values_at("forum_id", "forum", "title")
    drafts = rows.select { |row| row["type"] == "draft" }.index_by { |row| row["id"] }
    expected = %w[subject destination_type destination_id destination_name forum_id forum]
    assert_equal ["", "Topic", @topic.id, "Summit", @forum.id, "Mountain club"], drafts.fetch(reply.id).values_at(*expected)
    assert_equal ["Re: Route", "Topic", copy.id, "Summit", other.id, "Archive"], drafts.fetch(original.id).values_at(*expected)
    assert_equal ["Maps", "Forum", @forum.id, "Mountain club", @forum.id, "Mountain club"], drafts.fetch(new_topic.id).values_at(*expected)
    writing = data.fetch("My writing.txt")
    assert_includes writing, "Mountain club · Summit · Post #"
    assert_includes writing, "Archive · Summit · Post #"
    assert_includes writing, "Draft · Mountain club · Summit\nLocal reply"
    assert_includes writing, "Draft · Archive · Summit · Re: Route\nImported reply"
    assert_includes writing, "Draft · Mountain club · Maps\nTrail notes"
    refute_match(/Discussion|Trip/, writing)
  end

  test "missing, hidden, moved or expired draft destinations never reveal content, filenames or labels" do
    sign_in @reader
    private_forum = @forum.category.forums.create!(name: "Restricted location")
    moved = @forum.start_topic(@reader, "Moved topic", "Moved contribution")
    original = save_draft(moved, "Moved reply", imported: true)
    file = DraftFile.hold!(draft: original, name: "Restricted document", bytes: "Confidential data")
    file.update!(released_at: Time.current)
    save_draft(private_forum, "Restricted message")
    moved.update!(forum: private_forum)
    private_forum.update!(access_mode: "staff")
    hidden = @forum.start_topic(@peer, "Hidden topic", "Hidden content")
    save_draft(hidden, "Hidden draft")
    hidden.posts.sole.update_column(:removed_at, Time.current)
    save_draft(@topic, "Expired draft", imported: true, expires_at: 1.minute.ago)
    save_draft(@topic, "Orphan reply").update_column(:destination_id, Topic.maximum(:id) + 1)
    save_draft(@forum, "Orphan note").update_column(:destination_id, Forum.maximum(:id) + 1)
    save_draft(@topic, "Neighbour draft", member: @peer)
    data = download
    assert_includes data.fetch("My writing.txt"), "First post"
    refute_match(/Restricted|Moved |Hidden |Expired draft|Orphan |Neighbour draft|Confidential data/, data.values.join)
    refute data.key?("draft-files/#{file.id}.bin")
    assert_empty archive_rows(data).pluck("type") & %w[draft draft_file]
  end

  test "only a readable forum-specific search includes its forum name and filters stay reusable" do
    sign_in @reader
    saved = SavedSearch.create!(member: @reader, name: "Hiking", forum: @forum, criteria: { q: "map" }.to_json)
    SavedSearch.create!(member: @reader, name: "Everywhere", criteria: { q: "trails" }.to_json)
    SavedSearch.create!(member: @peer, name: "Private search", forum: @forum, criteria: { q: "personal" }.to_json)
    @forum.update!(name: "Day trips")
    rows = download_rows.select { |row| row["type"] == "search" }
    assert_equal [
      { "type" => "search", "name" => "Hiking", "forum" => "Day trips", "filters" => saved.filters.as_json },
      { "type" => "search", "name" => "Everywhere", "filters" => { "q" => "trails" } }
    ], rows
    @forum.update!(access_mode: "staff")
    restricted = download
    refute_match(/Day trips|Hiking|Private search/, restricted.values.join)
    assert_includes restricted.fetch("data.jsonl"), "Everywhere"
  end

  test "only authors get their poll timing, including early closure, automatic deadlines and historical ballots" do
    sign_in @reader
    start = 2.days.ago.change(usec: 123456)
    timed = Poll.create!(topic: @topic, member: @reader, question: "Venue?", options: %w[Park Cafe], days: 7, created_at: start)
    timed.votes.create!(member: @peer, choice: 1)
    historic = Poll.create!(topic: @forum.start_topic(@reader, "Last season", "Older discussion"), member: @reader,
      question: "Previous venue?", options: %w[Hall Beach], closed_at: start, historical_counts: [0, 1])
    historic.historical_votes.create!(member: @peer, choice: 2)
    automatic = Poll.create!(topic: @forum.start_topic(@reader, "Weekend", "Weekend plans"), member: @reader,
      question: "Hike?", options: %w[Yes No], days: 1, created_at: start)
    other = @forum.start_topic(@peer, "Outside", "Other body")
    Poll.create!(topic: other, member: @peer, question: "Another member's poll?", options: %w[Red Blue], days: 3)

    entries = download_rows
    rows = entries.select { |row| row["type"] == "poll" }.index_by { |row| row["id"] }
    assert_equal [timed.id, historic.id, automatic.id].sort, rows.keys.sort
    fields = %w[days deadline closed_at historical]
    assert_equal [7, timed.deadline.utc.iso8601(6), nil, false], rows.fetch(timed.id).fetch_values(*fields)
    assert_equal [nil, nil, start.utc.iso8601(6), true], rows.fetch(historic.id).fetch_values(*fields)
    assert_equal [1, automatic.deadline.utc.iso8601(6), nil, false], rows.fetch(automatic.id).fetch_values(*fields)
    assert_empty entries.pluck("type") & %w[vote historical_vote]
    rows.each_value { |row| assert_empty row.keys & %w[member_id votes voters historical_counts] }

    timed.update!(closed_at: Time.current)
    closed = download_rows.find { |row| row["type"] == "poll" && row["id"] == timed.id }
    assert_equal [7, timed.deadline.utc.iso8601(6), timed.closed_at.utc.iso8601(6), false], closed.fetch_values(*fields)
    @forum.update!(access_mode: "staff")
    refute_includes download_rows.pluck("type"), "poll"
  end

  private

  def save_draft(destination, body, member: @reader, **options)
    Draft.create!(member: member, destination: destination, body: body, version: SecureRandom.hex(16),
      submission_key: SecureRandom.uuid, **options)
  end

  def download_rows
    archive_rows(download)
  end

  def archive_rows(archive)
    archive.fetch("data.jsonl").lines.map { |line| JSON.parse(line) }
  end

  def download
    post personal_export_path, params: { member_id: @peer.id, current_password: "correct horse battery staple" }
    assert_response :success
    assert_equal "application/zip", response.media_type
    assert_includes response.headers["Cache-Control"], "no-store"
    assert_match(/attachment/, response.headers["Content-Disposition"])
    Zip::File.open_buffer(StringIO.new(response.body.b)) do |zip|
      return zip.to_h { |entry| [entry.name, entry.get_input_stream.read.dup.force_encoding("UTF-8")] }
    end
  end
end
