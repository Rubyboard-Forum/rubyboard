require "test_helper"

class RankTest < ActiveSupport::TestCase
  test "rank names are plain text and thresholds are unique nonnegative integers" do
    rank = Rank.create!(name: "  Contributor  ", minimum_posts: 0)
    assert_equal "Contributor", rank.name
    refute Rank.new(name: "contributor").valid?
    refute Rank.new(name: " ").valid?
    refute Rank.new(name: "<b>Editor</b>").valid?
    refute Rank.new(name: "x" * 33).valid?
    [0, -1, 1_000_001, "3.5", "5abc"].each do |threshold|
      refute Rank.new(name: "Other", minimum_posts: threshold).valid?, threshold.inspect
    end
    assert Rank.new(name: "Veteran", minimum_posts: 1_000_000).valid?
    assert Rank.create!(name: "Guide").special?
    assert Rank.create!(name: "Explorer").special?
    assert_equal 2, Rank.special.count
    assert_equal [rank], Rank.automatic.to_a
  end

  test "the ladder uses the highest reached threshold with no per-member queries" do
    member = create_member
    older = Rank.create!(name: "Regular", minimum_posts: 10)
    newer = Rank.create!(name: "Contributor", minimum_posts: 2)
    ladder = Rank::Ladder.new
    assert_no_queries do
      assert_nil ladder.for(member, visible_posts: 1)
      assert_equal newer, ladder.for(member, visible_posts: 2)
      assert_equal newer, ladder.for(member, visible_posts: 9)
      assert_equal older, ladder.for(member, visible_posts: 10)
      assert_equal older, ladder.for(member, visible_posts: 500)
    end
  end

  test "only manual ranks can be assigned and deleting one restores the automatic rank" do
    member = create_member
    auto = Rank.create!(name: "First day", minimum_posts: 0)
    guide = Rank.create!(name: "Guide")
    refute member.update(rank: auto)
    member.reload.update!(rank: guide)
    assert_equal guide, Rank::Ladder.new.for(member, visible_posts: 50)
    refute guide.update(minimum_posts: 10)
    guide.reload.destroy!
    assert_nil member.reload.rank_id
    refute member.staff?
    assert_equal auto, Rank::Ladder.new.for(member, visible_posts: 1)
  end
end
