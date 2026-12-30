require "minitest/autorun"
require_relative "../../lib/board_transfer"
require_relative "../../lib/board_move"
require_relative "../../lib/board_move/group_mail_record"

class GroupMailRecordTest < Minitest::Test
  Record = BoardMove::GroupMailRecord

  def setup
    @mail = {
      "type" => "mail_item", "id" => 61, "sender" => 9, "time" => 100, "sent" => true,
      "subject" => "Private subject", "body" => "Private body", "sent_labels" => ["Old projects"],
      "groups" => [
        { "id" => 3, "blind" => true },
        { "id" => 2, "name" => "Original header", "blind" => false },
        { "name" => "Retired team", "retired" => true, "blind" => true }
      ],
      "recipients" => [
        { "member" => 22, "kept" => false, "blind" => false, "read" => false },
        { "member" => 4, "kept" => true, "blind" => true, "read" => true, "via_group" => true,
          "inbox" => false, "labels" => ["Filed"], "replied" => true },
        { "member" => 9, "kept" => true, "blind" => false, "read" => false }
      ]
    }
    @names = { 3 => "Café & friends", 2 => "Later name" }
  end

  def build(mail = @mail, names: @names, expires: 201)
    Record.build(mail, names: names, expires: expires)
  end

  def test_historical_headers_supersede_the_directory_and_never_resolve_to_live_ids
    original = JSON.generate(@mail)
    row = build
    assert_equal original, JSON.generate(@mail)
    assert_equal @mail.except("groups"), row.except("groups", "imported_until")
    assert_equal 201, row["imported_until"]
    @names.fetch(3).replace("Renamed")
    assert_equal [
      { "name" => "Café & friends", "blind" => true, "retired" => true },
      { "name" => "Original header", "blind" => false, "retired" => true },
      { "name" => "Retired team", "blind" => true, "retired" => true }
    ], row["groups"]
    assert_raises(FrozenError) { row["groups"].first["name"].clear }
    assert_raises(FrozenError) { row["groups"].last["id"] = 3 }
    assert_raises(FrozenError) { row["groups"].clear }
    assert_equal row, build(row, names: {})
    parsed = JSON.parse(JSON.generate(row))
    assert_same parsed, Record.validate!(parsed)
    assert_equal [4, 9, 22], Record.participants(parsed)
  end

  def test_sent_only_and_delivery_only_letters_retain_the_original_roles
    sender_only = build(@mail.merge("recipients" => []))
    assert_empty sender_only["recipients"]
    assert_equal [9], Record.participants(sender_only)
    received = build(@mail.except("sent_labels").merge("sent" => false, "recipients" => [@mail["recipients"][1]]))
    refute received["sent"]
    assert_equal [4, 9], Record.participants(received)
    assert_equal @mail["recipients"][1], received["recipients"].first
  end

  def test_deadlines_are_exact_unsigned_timestamps_after_sending
    [101, 4_294_967_295].each do |deadline|
      assert_equal deadline, build(expires: deadline).fetch("imported_until")
    end
    [nil, -1, 0, 100, 101.0, "101", 4_294_967_296].each do |bad|
      assert_raises(BoardMove::Invalid) { build(expires: bad) }
    end
    assert_raises(BoardMove::Invalid) { Record.validate!(build.except("imported_until")) }
    assert_equal 201, build(@mail.merge("imported_until" => 201)).fetch("imported_until")
    assert_raises(BoardMove::Invalid) { build(@mail.merge("imported_until" => 200)) }
  end

  def test_invalid_or_missing_addresses_fail_without_echoing_private_content
    [nil, {}, { "3" => "Private name" }, Hash.new("Private default")].each do |names|
      assert_raises(BoardMove::Invalid) { build(names: names) }
    end
    [nil, 8, "", " ", "Private ", "Private\nname", "Private\u2028name", "\xFF", "x" * 256].each do |bad|
      error = assert_raises(BoardMove::Invalid) { build(names: { 3 => bad }) }
      refute_includes error.message, "Private"
      assert_raises(BoardMove::Invalid) { build(@mail.merge("groups" => [{ "id" => 3, "blind" => true, "name" => bad }])) }
    end
    assert_raises(BoardMove::Invalid) { build(@mail.merge("groups" => [@mail["groups"].first] * 2)) }
    assert_raises(BoardMove::Invalid) { Record.validate!(@mail.merge("imported_until" => 201)) }
  end

  def test_malformed_envelopes_cannot_become_canonical
    row = build
    [nil, [], {}, row.except("groups"), row.merge("groups" => []), row.merge("type" => "message"),
      row.merge("subject" => "Private\nsubject"), row.merge("subject" => "x" * 256),
      row.merge("recipients" => [row["recipients"][1].merge("blind" => false)]),
      row.merge("recipients" => [row["recipients"][0].merge("labels" => ["Private"])])].each do |bad|
      error = assert_raises(BoardMove::Invalid) { Record.validate!(bad) }
      refute_includes error.message, "Private"
    end
    assert_same row, Record.validate!(row)
    assert_raises(BoardMove::Invalid) { Record.participants(row.merge("sender" => 0)) }
  end
end
