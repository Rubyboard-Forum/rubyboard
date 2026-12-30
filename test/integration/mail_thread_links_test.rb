require "test_helper"

class MailThreadLinksTest < ActionDispatch::IntegrationTest
  setup do
    @alice = create_member(name: "Alice")
    @bob = create_member(name: "Bob")
    @clare = create_member(name: "Clare")
    @dave = create_member(name: "Dave")
    @owner = create_member(name: "Host", role: "owner")
  end

  test "canonical mixed thread roots are idempotent and batched for id-only objects" do
    root_a = direct(@bob, @alice, "First direct letter")
    root_b = imported(@clare, [@alice, @dave], "First imported letter")
    direct_a = direct(@alice, @bob, "Direct reply")
    direct_b = direct(@alice, @dave, "Cross-mailbox reply")
    imported_a = imported(@dave, [@alice, @bob], "Imported reply")
    imported_b = imported(@alice, [@clare], "Imported follow-up")
    expectations = { direct_a => root_a, direct_b => root_b, imported_a => root_a, imported_b => root_b }
    expectations.each do |child, root|
      link = MailThreadLink.link!(child, root)
      assert_equal link.id, MailThreadLink.link!(child, root).id
    end
    assert_equal 4, MailThreadLink.count
    assert_raises(MailThreadLink::Invalid) { MailThreadLink.link!(direct_a, root_b) }
    assert_raises(MailThreadLink::Invalid) { MailThreadLink.link!(root_a, direct_a) }
    assert_raises(MailThreadLink::Invalid) { MailThreadLink.link!(root_a, root_b) }
    assert_raises(MailThreadLink::Invalid) { MailThreadLink.link!(direct_b, imported_a) }
    assert_raises(MailThreadLink::Invalid) { MailThreadLink.link!(root_a, root_a) }
    assert_raises(MailThreadLink::Invalid) { MailThreadLink.link!(@alice, root_a) }
    assert_equal 4, MailThreadLink.count

    batch = PrivateMessage.where(id: [direct_a.id, direct_b.id]).select(:id).to_a +
      ImportedMessage.where(id: [imported_a.id, imported_b.id]).select(:id).to_a
    queries = []
    observer = ->(*arguments) { queries << arguments.last[:sql] }
    result = nil
    ActiveSupport::Notifications.subscribed(observer, "sql.active_record") do
      result = MailThreadLink.roots_for(batch, member: @alice)
    end
    assert_equal expectations, result
    assert_equal expectations, MailThreadLink.roots_for(batch)
    assert_equal 3, queries.count { |sql| sql.match?(/SELECT .*FROM "(?:mail_thread_links|private_messages|imported_messages)"/) }
    assert result.values.none? { |message| message.has_attribute?(:body) }
    assert_equal [root_a, root_b].to_set, result.values.to_set
    assert_empty MailThreadLink.roots_for(batch, member: @owner)
  end

  test "retained copy scopes exclude private headers, removed children and roots, expired rows and empty operators" do
    root = imported(@bob, [@alice], "Root private message")
    child = imported(@clare, [@alice, @dave], "Shared follow-up")
    # A header or an explicitly removed recipient copy gives no access.
    root.recipients.create!(member: @dave, kept: false, blind: true, opened: false)
    MailThreadLink.link!(child, root)
    assert_equal({ child => root }, MailThreadLink.roots_for([child], member: @alice))
    assert_empty MailThreadLink.roots_for([child], member: @dave)
    assert_empty MailThreadLink.roots_for([child], member: @bob)
    assert_equal({ child => root }, MailThreadLink.roots_for([child]))

    root.recipients.retained.where(member: @alice).update_all(kept: false)
    assert_empty MailThreadLink.roots_for([child], member: @alice)
    assert_equal({ child => root }, MailThreadLink.roots_for([child]))
    ImportedMessage.where(id: root.id).update_all(sent_copy: false)
    assert_empty MailThreadLink.roots_for([child])

    root_direct = direct(@alice, @bob, "Direct root")
    child_direct = direct(@bob, @alice, "Direct follow-up")
    MailThreadLink.link!(child_direct, root_direct)
    root_direct.update_columns(sender_removed_at: Time.current)
    assert_empty MailThreadLink.roots_for([child_direct], member: @alice)
    assert_equal({ child_direct => root_direct }, MailThreadLink.roots_for([child_direct], member: @bob))
    child_direct.update_columns(sender_removed_at: Time.current)
    assert_empty MailThreadLink.roots_for([child_direct], member: @bob)
    assert_equal({ child_direct => root_direct }, MailThreadLink.roots_for([child_direct]))
    root_direct.update_columns(recipient_removed_at: Time.current)
    assert_empty MailThreadLink.roots_for([child_direct])

    retained_root = direct(@alice, @bob, "Expiring root", imported_until: 1.hour.from_now)
    retained_child = imported(@bob, [@alice], "Retained child")
    MailThreadLink.link!(retained_child, retained_root)
    cutoff = Time.current
    assert_equal({ retained_child => retained_root }, MailThreadLink.roots_for([retained_child], member: @alice, at: cutoff))
    assert_empty MailThreadLink.roots_for([retained_child], member: @alice, at: cutoff + 2.hours)
    assert_empty MailThreadLink.roots_for([retained_child], at: cutoff + 2.hours)
  end

  test "a thread link jumps to the exact direct conversation page without reading its root on the redirect" do
    21.times { |index| direct(@alice, @bob, "Earlier direct #{index}") }
    root = direct(@bob, @alice, "The original direct letter")
    child = imported(@clare, [@alice, @dave], "Imported reference to direct root")
    MailThreadLink.link!(child, root)
    sign_in(@alice)
    get imported_message_path(child)
    assert_response :success
    link = mail_thread_root_path(kind: "mail_item", id: child.id)
    assert_select "a.mail-thread-link[href=?]", link, text: "View original thread message"
    assert_not_includes response.body, root.body
    assert_nil root.reload.read_at
    assert child.recipients.find_by!(member: @alice).opened?
    assert_not child.recipients.find_by!(member: @dave).opened?
    get link
    assert_redirected_to conversation_path(@bob, page: 2, anchor: "message-#{root.id}")
    assert_equal "private, no-store", response.headers["Cache-Control"]
    assert_nil root.reload.read_at
    follow_redirect!
    assert_response :success
    assert_select "article#message-#{root.id}"
    assert root.reload.read_at

    outsider = open_session
    outsider.sign_in(@dave)
    outsider.get imported_message_path(child)
    outsider.assert_response :success
    outsider.assert_select ".mail-thread-link", count: 0
    outsider.get link
    outsider.assert_response :not_found
    moderator = open_session
    moderator.sign_in(@owner)
    moderator.get link
    moderator.assert_response :not_found

    # A saved link can expire when either endpoint's own copy is removed.
    root.update_columns(recipient_removed_at: Time.current)
    get imported_message_path(child)
    assert_select ".mail-thread-link", count: 0
    get link
    assert_response :not_found
  end

  test "localized direct-to-imported links honor ignored conversations and never mark other copies read" do
    root = imported(@bob, [@alice, @dave], "Imported original")
    child = direct(@clare, @alice, "Direct follow-up")
    MailThreadLink.link!(child, root)
    @alice.update!(locale: "es-ES")
    ConversationIgnore.create!(member: @alice, peer: @clare)
    sign_in(@alice)
    get conversation_path(@clare)
    assert_response :success
    assert_select ".mail-thread-link", count: 0
    assert_nil child.reload.read_at
    get conversation_path(@clare, show_once: 1)
    link = mail_thread_root_path(kind: "message", id: child.id)
    assert_select "a.mail-thread-link[href=?]", link, text: "Ver mensaje inicial del hilo"
    assert_not_includes response.body, root.body
    assert child.reload.read_at
    root_copy = root.recipients.find_by!(member: @alice)
    other_copy = root.recipients.find_by!(member: @dave)
    assert_not root_copy.opened?
    get link
    assert_redirected_to imported_message_path(root)
    assert_not root_copy.reload.opened?
    assert_not other_copy.reload.opened?
    follow_redirect!
    assert_response :success
    assert root_copy.reload.opened?
    assert_not other_copy.reload.opened?
    assert_select ".translation_missing", count: 0

    # A thread pointer cannot override an ignored root's existing behavior.
    ConversationIgnore.create!(member: @alice, peer: @bob)
    root_copy.update_columns(opened: false, opened_at: nil)
    get link
    follow_redirect!
    assert_response :success
    assert_not_includes response.body, root.body
    assert_not root_copy.reload.opened?

    child.update_columns(recipient_removed_at: Time.current)
    get link
    assert_response :not_found
  end

  test "personal ZIP references only other records from the same retained mailbox and changes no read flags" do
    root_direct = direct(@bob, @alice, "Private direct root")
    root_imported = imported(@clare, [@alice], "Private imported root")
    shared_child = imported(@bob, [@alice, @dave], "Shared child")
    direct_child = direct(@dave, @alice, "Direct child")
    MailThreadLink.link!(shared_child, root_direct)
    MailThreadLink.link!(direct_child, root_imported)
    alice_rows = archive_rows(@alice)
    get_row = ->(rows, kind, message) { rows.find { |row| row["type"] == kind && row["id"] == message.id } }
    assert_equal({ "type" => "message", "id" => root_direct.id },
      get_row.call(alice_rows, "imported_mail", shared_child).fetch("thread_root"))
    assert_equal({ "type" => "imported_mail", "id" => root_imported.id },
      get_row.call(alice_rows, "message", direct_child).fetch("thread_root"))
    assert get_row.call(alice_rows, "message", root_direct)
    assert get_row.call(alice_rows, "imported_mail", root_imported)
    dave_rows = archive_rows(@dave)
    assert_not get_row.call(dave_rows, "imported_mail", shared_child).key?("thread_root")
    assert_not get_row.call(dave_rows, "message", direct_child).key?("thread_root")
    assert_nil get_row.call(dave_rows, "message", root_direct)
    assert_nil get_row.call(dave_rows, "imported_mail", root_imported)
    assert_nil root_direct.reload.read_at
    assert_nil direct_child.reload.read_at
    assert root_imported.recipients.none?(&:opened?)
    assert shared_child.recipients.none?(&:opened?)

    root_imported.recipients.retained.where(member: @alice).update_all(kept: false)
    root_direct.update_columns(recipient_removed_at: Time.current)
    alice_rows = archive_rows(@alice)
    assert_not get_row.call(alice_rows, "imported_mail", shared_child).key?("thread_root")
    assert_not get_row.call(alice_rows, "message", direct_child).key?("thread_root")
    assert_nil get_row.call(alice_rows, "message", root_direct)
    assert_nil get_row.call(alice_rows, "imported_mail", root_imported)

    expiring = direct(@bob, @alice, "Expiring root", imported_until: 1.hour.from_now)
    surviving = imported(@bob, [@alice], "Surviving child")
    MailThreadLink.link!(surviving, expiring)
    travel 2.hours do
      late_rows = archive_rows(@alice)
      assert_not get_row.call(late_rows, "imported_mail", surviving).key?("thread_root")
      assert_nil get_row.call(late_rows, "message", expiring)
    end
  end

  test "database integrity, expiry cascades and raw invalid chain links do not expose cycles" do
    root = direct(@bob, @alice, "Direct root", imported_until: 1.hour.from_now)
    child = imported(@alice, [@bob], "Imported child")
    link = MailThreadLink.link!(child, root)
    unrelated_root = imported(@alice, [@clare], "Unrelated root")
    unrelated_child = direct(@clare, @alice, "Unrelated child")
    unrelated = MailThreadLink.link!(unrelated_child, unrelated_root)
    assert_database_error(ActiveRecord::RecordNotUnique) do
      MailThreadLink.insert_all!([{ child_imported_message_id: child.id, root_imported_message_id: unrelated_root.id }])
    end
    assert_database_error(ActiveRecord::StatementInvalid) do
      MailThreadLink.insert_all!([{ child_private_message_id: root.id, root_private_message_id: root.id }])
    end
    assert_database_error(ActiveRecord::InvalidForeignKey) do
      MailThreadLink.insert_all!([{ child_private_message_id: -1, root_private_message_id: root.id }])
    end
    # Application guards reject cycles. Even a low-level inconsistent row
    # cannot create a usable cycle in the member or operator view.
    cycle = MailThreadLink.insert_all!([{ child_private_message_id: root.id, root_imported_message_id: child.id }], returning: [:id]).rows.sole.first
    assert_empty MailThreadLink.roots_for([root, child], member: @alice)
    assert_empty MailThreadLink.roots_for([root, child])
    MailThreadLink.where(id: cycle).delete_all
    assert_equal({ child => root }, MailThreadLink.roots_for([child], member: @alice))
    travel 2.hours do
      PrivateMessage.purge_expired!
      assert_not MailThreadLink.exists?(link.id)
      assert ImportedMessage.exists?(child.id)
      assert MailThreadLink.exists?(unrelated.id)
    end
    unrelated_child.destroy!
    assert_not MailThreadLink.exists?(unrelated.id)
  end

  private

  def direct(sender, recipient, body, **attrs)
    PrivateMessage.create!(sender: sender, recipient: recipient, body: body,
      submission_key: SecureRandom.hex(16), **attrs)
  end

  def imported(sender, recipients, body)
    letter = ImportedMessage.create!(sender: sender, sent_copy: true, body: body,
      subject: "Synthetic subject", expires_at: 20.days.from_now)
    recipients.each { |member| letter.recipients.create!(member: member, kept: true, blind: false, opened: false) }
    letter
  end

  def archive_rows(member)
    file = PersonalArchive.new(member).build
    Zip::File.open_buffer(StringIO.new(file.read)) do |zip|
      return zip.read("data.jsonl").lines.map { |line| JSON.parse(line) }
    end
  ensure
    file&.close
  end
end
