require "test_helper"

class ImportedContactLimitTest < ActiveSupport::TestCase
  setup do
    @writer = create_member(name: "Newcomer")
    @sender = create_member(name: "Original")
    @peer = create_member(name: "Peer")
    @unknown = create_member(name: "Elsewhere")
    SpamSetting.current.update!(new_contact_limit: 1)
  end

  test "an actual retained delivery permits a reply at quota and consumes no introduction" do
    incoming(@sender)
    deliver(@sender)
    deliver(@peer)
    assert_limit(@unknown)
    extra = create_member(name: "OtherSender")
    letter = incoming(extra, sent_copy: false)
    assert_difference "PrivateMessage.count", 1 do
      deliver(extra)
    end
    refute letter.recipients.sole.opened?
    assert_limit(@unknown)
  end

  test "a delivered BCC or group copy allows a reply only to the actual sender" do
    deliver(@peer)
    letter = incoming(@sender, blind: true)
    letter.recipients.create!(member: @unknown, kept: true, blind: true, opened: false)
    deliver(@sender)
    assert_limit(@unknown)

    group_sender = create_member(name: "GroupSender")
    group = incoming(group_sender, via_group: true)
    group.address_groups.create!(name: "Earlier club", blind: false)
    group.recipients.create!(member: @unknown, kept: true, blind: false, via_group: true, opened: false)
    deliver(group_sender)
    assert_limit(@unknown)
  end

  test "an expired or removed delivery, outgoing copy and group header alone give no exemption" do
    deliver(@peer)
    incoming(@sender, expires_at: Time.current)
    letter = incoming(@sender, blind: true)
    MessageCopy.new(@writer, "received", letter.id).remove!
    assert_not letter.recipients.sole.kept?
    group = Group.create!(name: "Header")
    group.members << @writer
    header = ImportedMessage.create!(sender: @sender, sent_copy: true, body: "Group", expires_at: 1.day.from_now)
    header.address_groups.create!(group: group, name: "Header", blind: true)
    header.recipients.create!(member: @unknown, kept: true, opened: false, blind: false)
    sent = ImportedMessage.create!(sender: @writer, sent_copy: true, body: "Sent", expires_at: 1.day.from_now)
    sent.recipients.create!(member: @sender, kept: true, opened: true, blind: false)
    assert_limit(@sender)
    assert_limit(@unknown)
  end

  test "a later imported reply does not erase a slot charged to the newcomer" do
    travel_to(2.hours.ago) { deliver(@sender) }
    incoming(@sender, created_at: 1.hour.ago)
    assert_limit(@peer)
  end

  test "known senders still control delivery and ordinary safety limits still apply" do
    deliver(@peer)
    incoming(@sender)
    @sender.update!(receive_private_messages: false)
    assert_raises(PostingPolicy::Blocked) { deliver(@sender) }
    @sender.update!(receive_private_messages: true)
    block = MessageBlock.create!(member: @sender, blocked: @writer)
    assert_raises(PostingPolicy::Blocked) { deliver(@sender) }
    block.destroy!
    SpamSetting.current.update!(new_member_links: 0)
    error = assert_raises(SpamProtection::Blocked) { deliver(@sender, "See https://example.test/") }
    assert_equal "links", error.signal
    4.times { deliver(@sender) }
    error = assert_raises(PostingPolicy::Blocked) { deliver(@sender) }
    assert_equal I18n.t("spam_members.message_rate"), error.message
  end

  private

  def incoming(sender, created_at: 2.days.ago, expires_at: 1.day.from_now, sent_copy: true, blind: false, via_group: false)
    letter = ImportedMessage.create!(sender: sender, sent_copy: sent_copy, body: "Letter", created_at: created_at, expires_at: expires_at)
    letter.recipients.create!(member: @writer, kept: true, opened: false, blind: blind, via_group: via_group)
    letter
  end

  def deliver(peer, body = "Hello")
    PrivateMessage.deliver!(@writer, peer.id, body: body, key: SecureRandom.hex(16))
  end

  def assert_limit(peer)
    error = assert_raises(SpamProtection::Blocked) { deliver(peer) }
    assert_equal "contacts", error.signal
  end
end
