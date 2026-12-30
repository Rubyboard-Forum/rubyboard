require "test_helper"

class ChatTranscriptTest < ActionDispatch::IntegrationTest
  setup do
    @reader = create_member
    @other = create_member(name: "Moth")
    @room = BoardExtension.install!(BoardExtension.sample("live-chat"))
    @room.switch!(true)
    sign_in(@reader)
  end

  test "an idle room has no response body and the next line is delivered once" do
    get root_path
    tag = css_select("[data-room]").sole["data-etag"]
    assert tag.present?
    assert_unchanged(tag)
    line = @room.chat_lines.create!(member: @other, body: "Heading out at noon")
    next_tag = assert_changed(tag)
    assert_select "[data-line]", text: /Heading out at noon/
    assert_select "button", count: 0
    assert_unchanged(next_tag)

    line.destroy!
    assert_changed(next_tag)
    assert_select ".empty-chat"
  end

  test "a conditional poll still checks blocks, room visibility and login" do
    @room.chat_lines.create!(member: @other, body: "private to the room")
    get room_lines_path(@room)
    tag = response.headers.fetch("ETag")
    block = MessageBlock.create!(member: @other, blocked: @reader)
    hidden = assert_changed(tag)
    assert_not_includes response.body, "private to the room"
    assert_unchanged(hidden)
    block.destroy!
    assert_changed(hidden)
    assert_includes response.body, "private to the room"

    @room.switch!(false)
    poll(tag)
    assert_response :not_found
    @room.switch!(true)
    delete session_path
    poll(tag)
    assert_redirected_to new_session_path
  end

  test "staff controls, language and names can change even when the line IDs stay the same" do
    @room.chat_lines.create!(member: @other, body: "hello")
    get room_lines_path(@room)
    tag = response.headers.fetch("ETag")
    @other.update_column(:name, "Maple")
    new_name = assert_changed(tag)
    assert_includes response.body, "Maple"
    assert_not_includes response.body, "Moth"
    delete session_path
    owner = create_member(name: "Host", role: "owner")
    sign_in(owner)
    staff = assert_changed(new_name)
    assert_select "button", count: 1
    owner.update!(locale: "es-ES")
    spanish = assert_changed(staff)
    assert_select "button[aria-label=?]", I18n.t!("extensions.chat.remove", locale: "es-ES", name: "Maple")
    assert_unchanged(spanish)
  end

  test "expiry alone invalidates the transcript" do
    @room.chat_lines.create!(member: @other, body: "yesterday", created_at: 24.hours.ago + 1.minute)
    get room_lines_path(@room)
    assert_select "[data-line]", count: 1
    tag = response.headers.fetch("ETag")
    travel 2.minutes do
      assert_changed(tag)
      assert_select ".empty-chat"
    end
  end

  private

  def poll(tag)
    get room_lines_path(@room), headers: { "If-None-Match" => tag }, xhr: true
  end

  def assert_changed(tag)
    poll(tag)
    assert_response :ok
    assert_includes response.headers.fetch("Cache-Control"), "no-store"
    current = response.headers.fetch("ETag")
    assert_not_equal tag, current
    current
  end

  def assert_unchanged(tag)
    poll(tag)
    assert_response :not_modified
    assert_empty response.body
    assert_equal tag, response.headers.fetch("ETag")
    assert_includes response.headers.fetch("Cache-Control"), "no-store"
  end
end
