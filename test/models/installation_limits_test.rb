require "test_helper"

class InstallationLimitsTest < ActiveSupport::TestCase
  setup do
    @saved = ENV.to_h.slice("RUBYBOARD_MAIL_LIMIT", "RUBYBOARD_MEDIA_MIB")
    ENV["RUBYBOARD_MAIL_LIMIT"] = "10"
    ENV["RUBYBOARD_MEDIA_MIB"] = "1"
  end
  teardown do
    %w[RUBYBOARD_MAIL_LIMIT RUBYBOARD_MEDIA_MIB].each { |key| ENV[key] = @saved[key] }
  end

  test "reserves account capacity, charges actual deliveries and rolls over at UTC month" do
    member = create_member
    MailBudget.reserve!(9)
    assert_raises(MailBudget::Exhausted) { MailBudget.reserve!(1) }
    assert_equal 9, MailBudget.used
    assert AccountMailer.deliver(AccountMailer.recovery(member, "test"))
    assert_equal 10, MailBudget.used
    assert_not AccountMailer.deliver(AccountMailer.recovery(member, "test"))
    assert_equal 1, ActionMailer::Base.deliveries.size
    travel 32.days do
      assert_equal 0, MailBudget.used
      MailBudget.reserve!(1)
      assert_equal 1, MailBudget.used
    end
  end

  test "board allowance counts stored bytes and permits smaller replacements" do
    member = create_member
    Avatar.create!(member: member, jpeg_data: "a" * 1.megabyte)
    assert_equal 1.megabyte, MediaBudget.used
    assert_raises(BoardImage::Invalid) { MediaBudget.check!(1) }
    assert_nil MediaBudget.check!(-100)
    ENV.delete("RUBYBOARD_MEDIA_MIB")
    assert_nil MediaBudget.check!(100)
  end
end
