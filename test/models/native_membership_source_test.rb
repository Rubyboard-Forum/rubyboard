require "test_helper"

class NativeMembershipSourceTest < ActiveSupport::TestCase
  # The source adapter already converts native IDs into integers and stores
  # a copy of the exact source row. Exercise its interpretation of flags.
  class Source < BoardMove::NativeAccessSource
    def initialize(engine, fixture)
      super(nil, engine)
      @fixture = fixture
    end

    private

    def rows(table, fields: nil)
      @fixture.fetch(table, []).each { |row| yield row.stringify_keys }
    end
  end

  class Records < Array
    def add(kind, **row)
      self << row.stringify_keys.merge("type" => kind)
    end
  end

  test "only an explicit phpBB zero can make a membership active" do
    rows = [0, "0", "pending", nil, 1, "1"].map do |value|
      { user_id: 8, group_id: 12, user_pending: value }
    end
    rows << { user_id: 8, group_id: 12 }
    data = Records.new
    Source.new("phpbb33", "user_group" => rows).write(data)
    assert_equal [true, true, false, false, false, false, false], data.pluck("active")
    data.each { |row| assert_equal row, BoardMove::AccessRecord.validate!(row) }
  end

  test "SMF distinguishes permanent restrictions from an expired timestamp of zero" do
    [ "smf20", "smf21" ].each do |engine|
      data = Records.new
      expires = [nil, 0, "0", 2.days.ago.to_i, 1.day.from_now.to_i]
      groups = expires.each_with_index.map do |stamp, i|
        { id_ban_group: i + 1, ban_time: 1.year.ago.to_i, expire_time: stamp, cannot_post: 1 }
      end
      triggers = (1..5).map { |id| { id_member: 10, id_ban_group: id } }
      Source.new(engine, "ban_groups" => groups, "ban_items" => triggers).write(data)
      bans = data.select { |row| row["table"] == "ban_items" }
      assert_equal [true, false, false, false, true], bans.pluck("active")
      assert_equal 0, bans.first["ends"]
    end
  end

  test "implicit audiences and automatic groups are retained without creating named assignments" do
    record = { id_member: 10, id_group: 0, additional_groups: "5, 6,5", id_post_group: 12 }
    data = Records.new
    Source.new("smf21", "members" => [record]).write(data)
    assert_equal [0, 5, 6, 12], data.pluck("group")
    assignments = BoardMove::AccessRecord::Memberships.new
    data.each { |row| assignments.add(row) }
    assert_equal [5, 6], data.select { |row| assignments.include?(row) }.pluck("group")
  end
end
