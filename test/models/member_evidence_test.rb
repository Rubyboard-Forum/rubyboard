require "test_helper"

class MemberEvidenceTest < ActiveSupport::TestCase
  test "only the exact generated address and empty contacts disappear" do
    [nil, "", "\t ", "　", "rb-0123456789ab-1@example.invalid"].each do |address|
      assert_nil BoardMove::MemberEvidence.contact(address)
    end
    %w[rb-0123456789ab-0@example.invalid rb-0123456789ab-1@example.org
       rb-0123456789aB-1@example.invalid Ángela+7@example.invalid].each do |address|
      assert_equal address, BoardMove::MemberEvidence.contact(address)
    end
    [false, 0, [], {}, "x\0", "x" * 65_536].each do |invalid|
      %w[email original_name earlier_name].each do |field|
        assert_raises(BoardMove::Invalid) { BoardMove::MemberEvidence.validate!(field => invalid) }
      end
    end
  end

  test "protected originals are strictly tied to one native member" do
    data = { "baseline" => "0" * 64, "email" => "private@example.test", "earlier_name" => "Márta López" }
    entry = { "kind" => "member_evidence", "table" => "member_evidence", "member" => 5, "id" => 5,
      "time" => 0, "data" => data }
    valid = BoardMove::HistoryRecord.build(entry, engine: "smf21", origin: "1" * 32)
    assert_equal({ "member" => 5 }, valid.fetch("original"))
    [data.except("email"), data.except("earlier_name")].each do |fields|
      assert_equal fields, BoardMove::HistoryRecord.validate!(valid.merge("data" => fields)).fetch("data")
    end
    invalid_data = [data.slice("baseline"), data.merge("baseline" => "a"), data.merge("earlier_name" => " "),
      data.merge("other" => "unexpected"), data.merge("email" => "rb-abcdef123456-321@example.invalid")]
    invalid = [{ "member" => 8 }, { "table" => "users" }, { "id" => 4 }, { "time" => 23 }, { "expires" => 12 },
      { "engine" => "rubyboard" }, { "original" => { "member" => 5, "actor" => 4 } }]
    (invalid + invalid_data.map { |fields| { "data" => fields } }).each do |changes|
      error = assert_raises(BoardMove::Invalid) { BoardMove::HistoryRecord.validate!(valid.merge(changes)) }
      refute_includes error.message, "private@example.test"
    end
  end
end
