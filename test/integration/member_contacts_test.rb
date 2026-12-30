require "test_helper"

class MemberContactsTest < ActionDispatch::IntegrationTest
  setup do
    @reader = create_member(name: "Maple")
    @peer = create_member(name: "River")
    @other = create_member(name: "Birch")
  end

  test "contacts are private, directional and idempotent and can be removed from the profile" do
    get member_contacts_path
    assert_redirected_to new_session_path
    get member_path(@peer)
    assert_select ".profile-contact", count: 0
    put member_contact_path(@peer)
    assert_redirected_to new_session_path

    sign_in(@reader)
    get conversations_path
    assert_select "a[href=?]", member_contacts_path, text: "My contacts"
    get member_path(@reader)
    assert_select ".profile-contact", count: 0
    get member_path(@peer)
    assert_select "button.profile-contact", text: "Add to contacts"
    assert_no_difference %w[Alert.count PrivateMessage.count Membership.count MessageBlock.count] do
      assert_difference "MemberContact.count", 1 do
        2.times do
          put member_contact_path(@peer), params: { member_id: @other.id, peer_id: @other.id }
          assert_redirected_to member_path(@peer)
        end
      end
    end
    contact = MemberContact.sole
    assert_equal [@reader.id, @peer.id], [contact.member_id, contact.peer_id]
    assert contact.created_at
    get member_path(@peer)
    assert_select "button.profile-contact", text: "Remove contact"
    get member_contacts_path
    assert_response :success
    assert_includes response.headers["Cache-Control"], "no-store"
    assert_select ".contacts-list .contact-row", count: 1
    assert_select ".contact-row a[href=?]", member_path(@peer), text: @peer.name
    assert_select ".contact-row a[href=?]", new_conversation_path(recipient_id: @peer.id)

    stranger = open_session
    stranger.sign_in(@peer)
    stranger.get member_contacts_path(member_id: @reader.id)
    stranger.assert_select ".contact-row", count: 0
    stranger.get member_path(@reader)
    stranger.assert_select "button.profile-contact", text: "Add to contacts"
    stranger.delete member_contact_path(@peer), params: { member_id: @reader.id }
    stranger.assert_redirected_to member_contacts_path
    assert_equal [contact], MemberContact.all
    delete member_contact_path(@peer), params: { from: "profile" }
    assert_redirected_to member_path(@peer)
    assert_empty MemberContact.all
    get member_path(@peer)
    assert_select "button.profile-contact", text: "Add to contacts"
  end

  test "pending, suspended, hidden and self contacts cannot be added interactively and archived contacts grant no rights" do
    suspended = create_member(name: "Suspended", suspended_at: Time.current)
    hidden = Member.create!(name: "OldFriend", suspended_at: Time.current, receive_private_messages: false)
    ArchiveIdentity.create!(member: hidden, status: "active")
    ImportReference.create!(source: "board", kind: "author", original_id: 44, local_id: hidden.id)
    guest = Member.create!(name: "OldGuest", suspended_at: Time.current)
    ArchiveIdentity.create!(member: guest, status: "guest")
    ImportReference.create!(source: "board", kind: "author", original_id: 45, local_id: guest.id)
    assert_raises(ActiveRecord::RecordInvalid) { MemberContact.create!(member: @reader, peer: guest) }
    assert_raises(ActiveRecord::RecordInvalid) { MemberContact.create!(member: @reader, peer: @reader) }
    sign_in(@reader)
    assert_no_difference "MemberContact.count" do
      put member_contact_path(@reader)
      assert_response :forbidden
      put member_contact_path(suspended)
      assert_response :forbidden
      put member_contact_path(hidden)
      assert_response :not_found
      put member_contact_path(guest)
      assert_response :not_found
    end
    get member_path(suspended)
    assert_response :success
    assert_select "button.profile-contact", count: 0
    MemberContact.create!(member: @reader, peer: suspended)
    MemberContact.create!(member: hidden, peer: @reader)
    assert_difference "MemberContact.count", 1 do
      MemberContact.insert_all!([{ member_id: @reader.id, peer_id: hidden.id, created_at: nil, updated_at: Time.current }], record_timestamps: false)
    end
    assert_nil MemberContact.find_by!(member: @reader, peer: hidden).created_at
    get member_contacts_path
    assert_response :success
    assert_select ".contact-row", count: 2
    assert_select ".contact-row a[href=?]", member_path(suspended), count: 1
    assert_select ".contact-row a[href=?]", member_path(hidden), count: 0
    assert_select ".contact-row", /OldFriend.*Profile unavailable/m
    assert_select ".contact-row a[href*='/messages/new']", count: 0
    get member_path(hidden)
    assert_response :not_found
    assert_not hidden.reload.login_allowed?
    assert_not hidden.accepts_private_messages?
    assert_not ForumAccess.for(hidden).owner?
    assert_empty hidden.memberships
    assert_not Member.online_for(@reader).exists?(hidden.id)
    delete member_contact_path(hidden)
    assert_redirected_to member_contacts_path
    assert_not MemberContact.exists?(member: @reader, peer: hidden)
    assert MemberContact.exists?(member: hidden, peer: @reader)
  end

  test "saved contacts respect current private messaging and board permissions" do
    sign_in(@reader)
    @peer.update!(receive_private_messages: false)
    put member_contact_path(@peer)
    assert_redirected_to member_path(@peer)
    get member_contacts_path
    assert_select ".contact-row a[href=?]", member_path(@peer), count: 1
    assert_select ".contact-row a[href*='/messages/new']", count: 0
    @peer.update!(receive_private_messages: true)
    get member_contacts_path
    assert_select ".contact-row a[href=?]", new_conversation_path(recipient_id: @peer.id)
    block = MessageBlock.create!(member: @peer, blocked: @reader)
    get member_contacts_path
    assert_select ".contact-row a[href*='/messages/new']", count: 0
    block.destroy!
    settings = BoardSetting.current
    settings.update!(read_only: true)
    get member_contacts_path
    assert_select ".contact-row a[href*='/messages/new']", count: 0
    settings.update!(read_only: false, review_first_post: true)
    get member_contacts_path
    assert_select ".contact-row a[href*='/messages/new']", count: 0
    assert MemberContact.exists?(member: @reader, peer: @peer)
  end

  test "contacts sort and paginate, with Spanish labels and accessible remove buttons" do
    @reader.update!(locale: "es-ES")
    21.times do |index|
      member = create_member(name: format("Friend%02d", 20 - index))
      MemberContact.create!(member: @reader, peer: member)
    end
    sign_in(@reader)
    get member_contacts_path
    assert_response :success
    assert_select "h1", "Mis contactos"
    assert_select ".contact-row", count: 20
    assert_equal "Friend00", css_select(".contact-name a").first.text
    assert_select "button[aria-label='Eliminar a Friend00 de tus contactos']"
    assert_select ".pages a[rel=next]"
    get member_contacts_path(page: 2)
    assert_select ".contact-row", count: 1
    assert_select ".contact-name a", text: "Friend20"
    assert_select ".pages [aria-current=page]", text: "2"
  end

  test "account closure clears both directions and the database prevents duplicate and self contact rows" do
    MemberContact.create!(member: @reader, peer: @peer)
    MemberContact.create!(member: @peer, peer: @reader)
    unrelated = MemberContact.create!(member: @other, peer: @peer)
    assert_database_error(ActiveRecord::RecordNotUnique) do
      MemberContact.insert_all!([{ member_id: @reader.id, peer_id: @peer.id }])
    end
    assert_database_error(ActiveRecord::StatementInvalid) do
      MemberContact.insert_all!([{ member_id: @reader.id, peer_id: @reader.id }])
    end
    sign_in(@reader)
    assert_difference "MemberContact.count", -2 do
      delete account_closure_path, params: { acknowledge: "1", confirm_name: @reader.name, current_password: "correct horse battery staple" }
      assert_redirected_to root_path
    end
    assert @reader.reload.closed?
    assert_equal [unrelated], MemberContact.all
    assert_raises(ActiveRecord::RecordInvalid) { MemberContact.create!(member: @peer, peer: @reader) }
  end
end
