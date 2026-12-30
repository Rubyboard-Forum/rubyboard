require "test_helper"

class MailboxWorkflowTest < ActionDispatch::IntegrationTest
  setup do
    @reader = create_member(name: "Reader")
    @peer = create_member(name: "RadioFan")
    sign_in @reader
  end

  test "browser previews never consume a message or its imported read receipt" do
    PrivateMessage.deliver!(@peer, @reader.id, body: "Are we meeting?", key: SecureRandom.hex(16))
    letter = ImportedMessage.create!(sender: @peer, sent_copy: false, subject: "Previous meeting",
      body: "Private text", created_at: 1.day.ago, expires_at: 48.hours.from_now)
    delivery = letter.recipients.create!(member: @reader, kept: true, blind: false, opened: false)
    [conversation_path(@peer), imported_message_path(letter)].each do |url|
      get url, headers: { "Sec-Purpose" => "prefetch" }
      assert_response :success
      head url
      assert_response :success
      get url, headers: { "Sec-Fetch-Dest" => "empty" }
      assert_response :success
    end
    assert_not delivery.reload.opened?
    assert_nil PrivateMessage.sole.read_at
    get imported_message_path(letter), headers: { "Sec-Fetch-Dest" => "document" }
    get conversation_path(@peer)
    assert delivery.reload.opened?
    assert PrivateMessage.sole.read_at
  end

  test "archive navigation keeps the selected mailbox when filters are cleared or a conversation is opened" do
    PrivateMessage.deliver!(@peer, @reader.id, body: "Club meeting", key: SecureRandom.hex(16))
    put conversation_archive_path(@peer)
    get conversations_path(archived: 1, name: "missing")
    assert_select "a[href=?]", conversations_path(archived: 1), "Show all messages"
    get conversation_path(@peer)
    assert_select ".heading a[href=?]", conversations_path(archived: 1), "Archived conversations"
    assert_select ".heading a[href=?]", personal_export_path, count: 0
    get conversations_path
    assert_select ".heading a[href=?]", personal_export_path, "Get your data"
  end

  test "imported mail returns to the selected folder and page and unread links survive opening" do
    folder = ImportedMailFolder.create!(member: @reader, name: "Radio notes", declared: true)
    letters = 21.times.map do |index|
      letter = ImportedMessage.create!(sender: @peer, sent_copy: false, subject: "Letter #{index}",
        body: "Private text", created_at: 1.day.ago, expires_at: 48.hours.from_now)
      letter.recipients.create!(member: @reader, kept: true, blind: false, opened: false)
      ImportedMailFiling.create!(imported_message: letter, imported_mail_folder: folder, sent: false)
      letter
    end
    get imported_messages_path(folder: "unread", label: folder.id, page: 2)
    url = css_select(".imported-letter strong a").sole["href"]
    assert_equal imported_message_path(letters.first, folder: "unread", label: folder.id, page: 2), url
    get url
    assert_response :success
    assert_select ".heading a[href=?]", imported_messages_path(folder: "unread", label: folder.id, page: 2)
    assert letters.first.recipients.sole.reload.opened?
    get url
    assert_response :success
    foreign = ImportedMailFolder.create!(member: @peer, name: "Private folder", declared: true)
    get imported_message_path(letters.first, label: foreign.id)
    assert_response :not_found
  end

  test "blocked and ignored members have independent pages and removals retain the other page" do
    attrs = @peer.slice(:password_digest, :verified_at).merge(created_at: Time.current, updated_at: Time.current)
    Member.insert_all!(31.times.map { |i| attrs.merge(name: "Peer#{i}", email: "peer#{i}@example.test") })
    peers = Member.where(name: 31.times.map { |i| "Peer#{i}" }).order(:id).to_a
    MessageBlock.insert_all!(peers.map { |peer| { member_id: @reader.id, blocked_id: peer.id } })
    MemberIgnore.insert_all!(peers.map { |peer| { member_id: @reader.id, ignored_id: peer.id } })
    get message_blocks_path(page: 2, ignored_page: 2)
    assert_response :success
    assert_select ".mailbox > section.panel", count: 3
    assert_select "form[action=?]", message_block_path(peers.first)
    assert_select "form[action=?]", member_ignore_path(peers.first)
    delete member_ignore_path(peers.first), params: { page: 2, ignored_page: 2 }
    assert_redirected_to message_blocks_path(page: 2, ignored_page: 2)
    follow_redirect!
    assert_response :success
    assert_select "form[action=?]", member_ignore_path(peers.first), count: 0
    delete message_block_path(peers.first), params: { page: 2, ignored_page: 2 }
    assert_redirected_to message_blocks_path(page: 2, ignored_page: 2)
    follow_redirect!
    assert_response :success
    assert_select "form[action=?]", message_block_path(peers.first), count: 0
  end

  test "a self-addressed letter opens the selected copy without marking the other one" do
    letter = ImportedMessage.create!(sender: @reader, sent_copy: true, subject: "My notes",
      body: "Private text", created_at: 1.day.ago, expires_at: 48.hours.from_now)
    copy = letter.recipients.create!(member: @reader, kept: true, blind: false, opened: false)
    get imported_messages_path
    url = css_select(".imported-letter strong a").sole["href"]
    assert_equal imported_message_path(letter, copy: "sent"), url
    assert_select "a.alert-new[href=?]", imported_message_path(letter, folder: "received")
    get url
    assert_response :success
    assert_not copy.reload.opened?
    assert_select ".heading a[href=?]", imported_messages_path
    get imported_message_path(letter, folder: "inbox")
    assert_response :success
    assert copy.reload.opened?
    assert_includes response.body, "From Reader"
  end

  test "a sent letter without a recorded recipient remains identifiable" do
    letter = ImportedMessage.create!(sender: @reader, sent_copy: true, subject: "Old note",
      body: "Private text", created_at: 1.day.ago, expires_at: 48.hours.from_now)
    get imported_messages_path(folder: "sent")
    assert_select ".imported-letter p", "To Recipient not recorded"
    assert_select ".imported-letter a[href=?]", imported_message_path(letter, folder: "sent")
  end

  test "member directory post counts are translated" do
    @reader.update!(locale: "es-ES")
    get members_path
    assert_select ".member-count", text: "0 mensajes", count: 2
    forum = Category.create!(name: "Club").forums.create!(name: "General")
    forum.start_topic(@peer, "Meeting", "Thursday")
    get members_path
    assert_select ".member-count", text: "1 mensaje"
  end
end
