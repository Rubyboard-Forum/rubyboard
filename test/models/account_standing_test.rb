require "test_helper"
require_relative "../../lib/board_move/account_standing"

class AccountStandingTest < ActiveSupport::TestCase
  Standing = BoardMove::AccountStanding

  test "phpBB restricted newcomers and warnings require review independent of guessed release or expiry" do
    Standing::PHPBB.each do |engine|
      [0, 3, 255].each do |limit|
        context = {"new_member_post_limit" => limit, "warnings_expire_days" => 1}
        assert_equal "newcomer", Standing.hold(engine, {"user_new" => 1, "user_warnings" => 25}, context)
        assert_equal "warning_review", Standing.hold(engine, {"user_new" => 0, "user_warnings" => 1}, context)
        assert_nil Standing.hold(engine, {"user_new" => 0, "user_warnings" => 0}, context)
      end
      assert_equal "newcomer", Standing.hold(engine, {"user_new" => 1}, {})
      assert_equal "warning_review", Standing.hold(engine, {"user_warnings" => 127}, {})
      assert_nil Standing.hold(engine, {"user_warnings" => nil, "user_new" => nil}, {})
      assert_equal "unknown_policy", Standing.hold(engine, {"user_warnings" => -1}, {})
      assert_equal "unknown_policy", Standing.hold(engine, {"user_warnings" => 128}, {})
      assert_equal "unknown_policy", Standing.hold(engine, {"user_new" => 2}, {})
    end
  end

  test "SMF checks inclusive mute and moderation thresholds even if warning toggle is off" do
    Standing::SMF.each do |engine|
      context = {"warning_watch" => 10, "warning_moderate" => 35, "warning_mute" => 60,
        "warning_enable" => 0, "warning_decrement" => 100, "postmod_active" => 0}
      [1, 10, 34].each { |score| assert_equal "warning_review", Standing.hold(engine, {"warning"=>score}, context) }
      [35, 59].each { |score| assert_equal "posting_review", Standing.hold(engine, {"warning"=>score}, context) }
      [60, 100].each { |score| assert_equal "warning_block", Standing.hold(engine, {"warning"=>score}, context) }
      assert_equal "warning_review", Standing.hold(engine, {"warning"=>100}, {"warning_mute"=>0,"warning_moderate"=>0})
      assert_equal "warning_block", Standing.hold(engine, {"warning"=>20}, {"warning_mute"=>20,"warning_moderate"=>10})
      assert_equal "posting_review", Standing.hold(engine, {"warning"=>20}, {"warning_moderate"=>20})
      assert_equal "warning_block", Standing.hold(engine, {"warning"=>20}, {"warning_mute"=>20})
      assert_equal "unknown_policy", Standing.hold(engine, {"warning"=>5}, {"warning_moderate"=>20})
      assert_equal "unknown_policy", Standing.hold(engine, {"warning"=>5}, {"warning_mute"=>20})
      assert_equal "unknown_policy", Standing.hold(engine, {"warning"=>1}, {})
      assert_equal "unknown_policy", Standing.hold(engine, {"warning"=>101}, context)
      assert_nil Standing.hold(engine, {"warning"=>0}, {})
      assert_nil Standing.hold(engine, {"warning"=>nil}, {})
    end
  end

  test "MyBB consent posting controls and stale deadlines are held without interpreting serialized warning actions" do
    context = {"enablewarningsystem"=>0,"maxwarningpoints"=>10,"coppa"=>"disabled"}
    blank = {"warningpoints"=>0,"moderateposts"=>0,"moderationtime"=>0,"suspendposting"=>0,
      "suspensiontime"=>0,"coppauser"=>0}
    assert_nil Standing.hold("mybb18", blank, context)
    assert_nil Standing.hold("mybb18", blank.transform_values { nil }, {})
    assert_equal "consent_review", Standing.hold("mybb18", blank.merge("coppauser"=>1,"suspendposting"=>1), context)
    %w[moderateposts suspendposting].each do |key|
      assert_equal "posting_review", Standing.hold("mybb18", blank.merge(key=>1), context)
    end
    %w[moderationtime suspensiontime].each do |key|
      [1, Time.now.to_i - 3600, Time.now.to_i + 3600, Standing::UINT].each do |deadline|
        assert_equal "posting_review", Standing.hold("mybb18", blank.merge(key=>deadline), context)
      end
      assert_equal "unknown_policy", Standing.hold("mybb18", blank.merge(key=>-1), context)
      assert_equal "unknown_policy", Standing.hold("mybb18", blank.merge(key=>Standing::UINT + 1), context)
    end
    [1, 10, Standing::UINT].each { |score| assert_equal "warning_review", Standing.hold("mybb18", blank.merge("warningpoints"=>score), context) }
    assert_equal "warning_review", Standing.hold("mybb18", {"warningpoints"=>1}, {})
    assert_equal "unknown_policy", Standing.hold("mybb18", {"coppauser"=>2}, {})
  end

  test "setting and account values remain exact small scalar types and no additional fields are accepted" do
    assert Standing.valid_context?("smf20", {})
    assert Standing.valid_context?("smf21", {"warning_enable"=>1,"warning_decrement"=>0,"postmod_active"=>1})
    assert Standing.valid_context?("phpbb33", {"new_member_post_limit"=>255,"warnings_expire_days"=>Standing::INT})
    assert Standing.valid_context?("mybb18", {"enablewarningsystem"=>1,"maxwarningpoints"=>Standing::INT,"coppa"=>"deny"})
    [
      ["smf20", {"warning_mute"=>-1}], ["smf21", {"warning_moderate"=>101}],
      ["smf21", {"warning_enable"=>true}], ["smf21", {"warning_decrement"=>nil}],
      ["smf21", {"warning_mute"=>"60"}], ["smf21", {"moderate"=>1}], ["smf21", {warning_mute: 60}],
      ["smf21", {"warning_mute"=>[60]}], ["phpbb30", {"new_member_post_limit"=>256}],
      ["phpbb31", {"warnings_expire_days"=>Standing::INT + 1}],
      ["mybb18", {"enablewarningsystem"=>2}], ["mybb18", {"maxwarningpoints"=>0}],
      ["mybb18", {"maxwarningpoints"=>1.0}], ["mybb18", {"coppa"=>"yes"}],
      ["mybb18", {"coppa"=>{"value"=>"deny"}}], ["mybb18", {"warning_settings"=>"1,20,0"}], ["unknown", {}]
    ].each do |engine, context|
      assert_not Standing.valid_context?(engine, context)
      assert_equal "unknown_policy", Standing.hold(engine, {}, context)
    end
    assert_equal "unknown_policy", Standing.hold("smf20", {"warning"=>"1"}, {})
    assert_equal "unknown_policy", Standing.hold("phpbb33", {"user_new"=>true}, {})
    assert_equal "unknown_policy", Standing.hold("mybb18", {"password"=>"fixture"}, {})
    assert_equal "unknown_policy", Standing.hold("mybb18", {"warningpoints"=>1.0}, {})
  end
end
