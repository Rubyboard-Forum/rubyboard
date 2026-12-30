require "test_helper"

class ProtectedMailFilingTest < ActiveSupport::TestCase
  setup do
    @binding = {
      "engine" => "smf21", "ids" => [18], "time" => 100, "sender" => 7, "sent" => true,
      "recipients" => [[8, 1], [9, 3], [10, 0]], "groups" => []
    }
    BoardMove::NativeMailIdentity::DIGESTS.each { |key| @binding[key] = "a" * 64 }
    @sent = { "role" => "sent", "member" => 7, "labels" => ["Café"], "baseline" => "b" * 64 }
    @received = @sent.merge("role" => "received", "member" => 9, "inbox" => false, "labels" => %w[Proofs Prints])
  end

  test "independent labels survive for a sender and a retained blind recipient" do
    record = filing([@sent, @received])
    binding, placements = BoardMove::NativeMailFiling.unpack(record)
    assert_equal @binding, binding
    assert_equal [@sent, @received], placements
    refute BoardMove::HistoryRecord.expired?(record, 199)
    assert BoardMove::HistoryRecord.expired?(record, 200)
  end

  test "a label needs exactly one retained matching side" do
    [
      [], [@sent, @sent], [@received, @received],
      [@sent.merge("member" => 8)], [@received.merge("member" => 10)],
      [@received.merge("member" => 11)], [@received.except("inbox")],
      [@received.merge("inbox" => 1)], [@sent.merge("inbox" => false)],
      [@received.merge("labels" => %w[Proofs Proofs])], [@sent.merge("labels" => [""])],
      [@sent.merge("baseline" => nil)], [@received.merge("text" => "unexpected")]
    ].each do |entries|
      assert_raises(BoardMove::Invalid) { filing(entries) }
    end
    @binding["sent"] = false
    assert_raises(BoardMove::Invalid) { filing([@sent]) }
  end

  test "the filing belongs to one letter and has a deadline" do
    record = filing([@received])
    [
      record.merge("time" => 101), record.merge("id" => 19),
      record.except("expires"), record.merge("expires" => 99),
      record.merge("member" => 8, "original" => { "member" => 8 }),
      record.merge("engine" => "smf20")
    ].each do |changed|
      assert_raises(BoardMove::Invalid) { BoardMove::HistoryRecord.validate!(changed) }
    end
  end

  test "a read date requires a surviving read recipient and a valid time" do
    direct = { "type" => "message", "id" => 18, "sender" => 7, "recipient" => 8, "body" => "Test",
      "time" => 100, "read" => true, "read_at" => 150, "imported_until" => 200 }
    original = BoardMove::MailItem.expand(direct)
    assert BoardMove::MailItem.direct?(BoardMove::MailItem.validate!(original))
    assert_equal 150, original["recipients"].sole["read_at"]
    [99, 200, nil, false, "150", Time.now.to_i + 60].each do |stamp|
      invalid = direct.merge("read_at" => stamp)
      assert_raises(BoardMove::Invalid) { BoardMove::MailItem.validate!(BoardMove::MailItem.expand(invalid)) }
    end
    %w[kept read].each do |flag|
      changed = original.deep_dup
      changed["recipients"].sole[flag] = false
      assert_raises(BoardMove::Invalid) { BoardMove::MailItem.validate!(changed) }
    end
  end

  test "protected read times cannot be assigned to a missing or deleted copy" do
    entry = { "role" => "received", "member" => 9, "read_at" => 120 }
    row = filing([@received]).merge("kind" => "mail_read_time", "table" => "mail_read_times")
    archive = lambda do |*entries|
      row["data"]["entries"] = JSON.generate(entries)
      BoardMove::HistoryRecord.validate!(row)
    end
    assert archive.call(entry)
    assert_raises(BoardMove::Invalid) { archive.call(entry, entry) }
    [{ "role" => "sent" }, { "member" => 10 }, { "member" => 11 },
      { "read_at" => 99 }, { "read_at" => 200 }, { "body" => "extra" }].each do |change|
      assert_raises(BoardMove::Invalid) { archive.call(entry.merge(change)) }
    end
  end

  private

  def filing(entries)
    row = { "kind" => "mail_filing", "table" => "mail_filings", "id" => 18, "member" => 7,
      "time" => 100, "expires" => 200,
      "data" => { "binding" => JSON.generate(@binding), "entries" => JSON.generate(entries) } }
    BoardMove::HistoryRecord.build(row, engine: "smf21", origin: "c" * 32)
  end
end
