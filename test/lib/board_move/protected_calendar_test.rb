require "minitest/autorun"
require_relative "../../../lib/board_transfer"
require_relative "../../../lib/board_move"
require_relative "../../../lib/board_move/history_cipher"
require_relative "../../../lib/board_move/history_record"
require_relative "../../ops/calendar_fixture"

class ProtectedCalendarTest < Minitest::Test
  Archive = BoardMove::ProtectedCalendar
  Invalid = BoardMove::Invalid

  def setup
    @base = { engine: "phpbb33", origin: "a" * 32, index: 1 }
    @event = CalendarFixture.rows.find { |row| row["engine"] == "mybb18" && row["kind"] == "event" }
  end

  def test_maximum_repeating_event_survives_private_history
    fields = @event.fetch("fields").merge("description" => "\x00" * 65_535, "repeats" => "\x01" * 65_535)
    row = @event.merge("fields" => fields)
    saved = Archive.build(row, **@base)
    assert_operator JSON.generate(row).bytesize, :<, 1024 * 1024
    cipher = BoardMove::HistoryCipher.new(SecureRandom.random_bytes(32))
    sealed = cipher.seal(saved, ["local", 1])
    recovered = cipher.open(sealed, ["local", 1])
    assert_equal row, Archive.read(recovered)
  end

  def test_no_forum_or_account_relationships_are_assigned
    CalendarFixture.rows.each do |row|
      saved = Archive.build(row, **@base)
      assert_equal row, Archive.read(saved)
      assert_empty saved.slice(*BoardMove::HistoryRecord::LINKS)
      assert_raises(Invalid) { Archive.read(saved.merge("forum" => 1)) }
      assert_raises(Invalid) { Archive.read(saved.merge("member" => 1)) }
      assert_raises(Invalid) { BoardMove::ProtectedHelp.read(saved) }
      assert_raises(Invalid) { Archive.read(saved.merge("expires" => 90)) }
    end
  end

  def test_snapshot_identity_is_stable_across_order_and_detects_a_changed_owner
    items = CalendarFixture.rows
    reordered = items.reverse.map { |item| item.merge("fields" => item["fields"].to_a.reverse.to_h) }
    assert_equal index(items), index(reordered)
    modified = @event.merge("fields" => @event.fetch("fields").merge("uid" => 52))
    refute_equal index([@event]), index([modified])
    assert_raises(Invalid) { index([@event, modified]) }
  end

  private

  def index(rows)
    snapshot = BoardMove::CatalogIndex.new(Archive)
    rows.each { |row| snapshot.add(row) }
    snapshot.hashes
  end
end
