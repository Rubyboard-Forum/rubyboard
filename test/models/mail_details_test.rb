require "minitest/autorun"
require_relative "../../lib/board_transfer"
require_relative "../../lib/board_move"
require_relative "../../lib/board_move/native_group_mail"

class MailDetailsTest < Minitest::Test
  def setup
    @details = { "engine" => "phpbb31", "fields" => { "icon_id" => 17, "message_edit_user" => 3,
      "message_edit_time" => 0, "message_edit_count" => 65_535, "bbcode_bitfield" => "A=",
      "message_edit_reason" => "<em>Ñ</em>&amp;" } }
    @mail = { "type" => "message", "id" => 1, "time" => 200, "imported_until" => 500, "read" => true,
      "sender" => 3, "recipient" => 4, "body" => "Good day", "details" => @details }
  end

  def test_inert_source_values_never_participate_in_identity_remapping
    mail = BoardMove::MailItem.validate!(BoardMove::MailItem.expand(@mail))
    assert BoardMove::MailItem.direct?(mail)
    mapped = BoardMove::MailItem.remap(mail) { |id| id + 100 }
    assert_equal 103, mapped["sender"]
    assert_equal 104, mapped.dig("recipients", 0, "member")
    assert_equal @details, mapped["details"]
    assert_equal 3, mapped.dig("details", "fields", "message_edit_user")
    assert_equal "<em>Ñ</em>&amp;", mapped.dig("details", "fields", "message_edit_reason")
  end

  def test_inert_details_survive_protected_only_envelopes
    mail = BoardMove::MailItem.expand(@mail).merge("type" => "mail_item", "groups" => [{ "id" => 22, "blind" => true }])
    group = BoardMove::GroupMailRecord.build(mail, names: { 22 => "Readers" }, expires: 500)
    row = BoardMove::NativeGroupMail.record(group, engine: "smf21", origin: "a" * 32, signature: "c" * 64)
    assert_equal @details, JSON.parse(row.dig("data", "original"))["details"]
    original = { "table" => "message", "member" => 3, "time" => 200, "expires" => 500, "id" => 1,
      "kind" => "undeliverable_mail", "original" => { "member" => 3 }, "engine" => "mybb18",
      "data" => { "participants" => "d" * 64, "original" => JSON.generate(@mail) } }
    assert_equal @mail, BoardMove::NativeUndeliverableMail.unpack(original)
  end

  def test_allowlisted_subsets_and_limits
    %w[phpbb30 phpbb31 phpbb32 phpbb33].each do |engine|
      fields = { "message_edit_reason" => "Ñ" * 255, "message_edit_time" => 4_294_967_295 }
      details = { "engine" => engine, "fields" => fields }
      assert_same details, BoardMove::MailDetails.validate!(details)
    end
    [0, 65_535].each do |icon|
      details = { "engine" => "mybb18", "fields" => { "icon" => icon } }
      assert_same details, BoardMove::MailDetails.validate!(details)
    end
  end

  def test_only_stock_parser_keys_and_actual_flags_can_be_stored
    { "phpbb33" => %w[enable_bbcode enable_magic_url enable_sig enable_smilies],
      "mybb18" => %w[smilieoff includesig] }.each do |engine, flags|
      flags.each do |name|
        [0, 1].each do |valid|
          details = { "engine" => engine, "fields" => { name => valid } }
          assert_same details, BoardMove::MailDetails.validate!(details)
        end
        [-1, 2, nil, true, "1", 1.0].each do |invalid|
          assert_raises(BoardMove::Invalid) { BoardMove::MailDetails.validate!("engine" => engine, "fields" => { name => invalid }) }
        end
      end
    end
    { "phpbb30" => ["bbcode_uid", 8], "smf20" => ["from_name", 255], "smf21" => ["from_name", 255] }.each do |engine, (key, size)|
      details = { "engine" => engine, "fields" => { key => "é" * size } }
      assert_same details, BoardMove::MailDetails.validate!(details)
      ["é" * (size + 1), 0, "Invalid\0"].each do |invalid|
        assert_raises(BoardMove::Invalid) { BoardMove::MailDetails.validate!("engine" => engine, "fields" => { key => invalid }) }
      end
    end
  end

  def test_native_fallbacks_alone_are_not_history
    assert_empty captured("phpbb31", { "enable_bbcode" => 0, "bbcode_uid" => "", "enable_smilies" => 0 })
    assert_empty captured("mybb18", { "smilieoff" => 1, "includesig" => 0 })
    assert_empty captured("smf21", { "from_name" => "" })
    assert_equal 0, captured("mybb18", { "smilieoff" => 0 }).dig("details", "fields", "smilieoff")
    assert_equal "A &amp; B", captured("smf20", { "from_name" => "A &amp; B" }).dig("details", "fields", "from_name")
  end

  def captured(engine, fields)
    {}.tap { |row| BoardMove::MailDetails.capture!(row, engine, fields, issue: ->(*) { flunk "Unexpected warning" }) }
  end

  def test_private_details_fail_closed_without_repeating_payloads
    invalid = [nil, [], {}, @details.merge("engine" => "smf21"), @details.merge("hidden" => 1),
      @details.merge("engine" => "mybb18"), { "engine" => "mybb18", "fields" => { "icon" => 65_536 } }]
    [{}, { "icon_id" => -1 }, { "message_edit_user" => true }, { "icon" => 5 },
      { "message_edit_reason" => "Private correction\0" }, { "bbcode_bitfield" => "x" * 256 },
      { "message_edit_count" => 65_536 }, { "message_edit_time" => 2**32 },
      { "message_edit_reason" => "\xff".force_encoding("UTF-8") }].each do |fields|
      invalid << @details.merge("fields" => fields)
    end
    invalid.each do |details|
      error = assert_raises(BoardMove::Invalid) do
        BoardMove::MailItem.validate!(BoardMove::MailItem.expand(@mail.merge("details" => details)))
      end
      refute_includes error.message, "Private correction"
    end
  end
end
