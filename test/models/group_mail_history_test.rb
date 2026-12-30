require "test_helper"

class GroupMailHistoryTest < ActiveSupport::TestCase
  setup do
    travel_to Time.utc(2026, 12, 21, 12)
    @now = Time.current.utc
    @sent = 100.days.ago.utc
    @deadline = 20.days.from_now.utc
    @row = {
      "type" => "mail_item", "id" => 71, "time" => @sent.to_i,
      "groups" => [{ "id" => 9, "blind" => true }], "imported_until" => @deadline.to_i
    }
  end

  test "each native source keeps the original group cutoff in both message modes" do
    BoardMove::ENGINES.each do |engine|
      %w[retained recent].each do |mode|
        history = BoardMove::MessageHistory.new(mode)
        assert_equal @deadline, history.window(engine, @row)
        assert_nil history.exclusion(engine, @row)
      end
    end
    travel 10.days do
      %w[retained recent].each do |mode|
        second_move = BoardMove::MessageHistory.new(mode)
        assert_equal @deadline, second_move.window("smf21", @row)
        assert_nil second_move.exclusion("smf21", @row)
      end
    end
    travel 20.days do
      %w[retained recent].each do |mode|
        expired = BoardMove::MessageHistory.new(mode)
        assert_equal @deadline, expired.window("mybb18", @row)
        assert_equal "past retention", expired.exclusion("mybb18", @row)
      end
    end
  end

  test "an individual letter with an archived file keeps its deadline without group headers" do
    letter = @row.except("groups")
    BoardMove::ENGINES.product(%w[recent retained]).each do |engine, mode|
      history = BoardMove::MessageHistory.new(mode)
      assert_equal @deadline, history.window(engine, letter)
      assert_nil history.exclusion(engine, letter)
      travel_to(@deadline) do
        assert_equal "past retention", BoardMove::MessageHistory.new(mode).exclusion(engine, letter)
      end
    end
  end

  test "recent mode also limits recovered group messages by the original sent date" do
    long_window = @row.merge("imported_until" => 120.days.from_now.to_i)
    retained = BoardMove::MessageHistory.new("retained")
    recent = BoardMove::MessageHistory.new("recent")
    assert_equal 120.days.from_now.utc, retained.window("phpbb33", long_window)
    assert_equal @sent + PrivateMessage::RETENTION, recent.window("phpbb33", long_window)
    assert_nil recent.exclusion("phpbb33", long_window)

    older = long_window.merge("time" => 200.days.ago.to_i)
    assert_nil retained.exclusion("phpbb33", older)
    assert_equal "past retention", recent.exclusion("phpbb33", older)
  end

  test "invalid native group cutoffs are rejected without renewal in both modes" do
    %w[retained recent].each do |mode|
      history = BoardMove::MessageHistory.new(mode)
      [@sent.to_i - 1, @sent.to_i, (@now + PrivateMessage::RETENTION + 1.second).to_i, nil, "bad"].each do |cutoff|
        invalid = @row.merge("imported_until" => cutoff)
        assert_raises(BoardMove::Invalid) { history.window("mybb18", invalid) }
        assert_raises(BoardMove::Invalid) { history.exclusion("mybb18", invalid) }
      end
      maximum = @row.merge("imported_until" => (@now + PrivateMessage::RETENTION).to_i)
      expected = mode == "retained" ? @now + PrivateMessage::RETENTION : @sent + PrivateMessage::RETENTION
      assert_equal expected, history.window("mybb18", maximum)
    end
  end

  test "ordinary native messages RubyBoard messages and SMF drafts keep their existing policies" do
    ordinary = @row.except("groups", "imported_until")
    native_group = @row.except("imported_until")
    rubyboard = @row.merge("imported_until" => 120.days.from_now.to_i)
    smf_draft = ordinary.merge("type" => "mail_draft", "imported_until" => 120.days.from_now.to_i)
    retained = BoardMove::MessageHistory.new("retained")
    recent = BoardMove::MessageHistory.new("recent")
    assert_equal @now + PrivateMessage::RETENTION, retained.window("smf20", ordinary)
    assert_equal @now + PrivateMessage::RETENTION, retained.window("smf20", native_group)
    assert_nil recent.window("smf20", ordinary)
    assert_nil recent.window("smf20", native_group)
    assert_equal 120.days.from_now.utc, retained.window("rubyboard", rubyboard)
    assert_equal 120.days.from_now.utc, recent.window("rubyboard", rubyboard)
    assert_equal 120.days.from_now.utc, retained.window("smf21", smf_draft)
    assert_equal @sent + PrivateMessage::RETENTION, recent.window("smf21", smf_draft)
  end
end
