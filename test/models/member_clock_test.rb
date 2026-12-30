require "test_helper"

class MemberClockTest < ActiveSupport::TestCase
  test "fixed offsets, including active daylight and quarter hours, do not acquire a regional clock" do
    [[345, 0, 0, 345], [-210, 1, 0, -150], [765, 2, 1, 825], [765, 2, 0, 765]].each do |offset, dst, active, expected|
      name = MemberClock.from_transfer("offset" => offset, "dst" => dst, "dst_active" => active)
      assert MemberClock.valid?(name)
      assert_equal expected, MemberClock.transfer(name)["offset"]
      Time.use_zone(MemberClock.resolve(name)) do
        [1, 7].each do |month|
          stamp = Time.utc(2020, month, 1, 23, 42, 0)
          assert_equal expected * 60, stamp.in_time_zone.utc_offset
          assert_equal stamp, stamp.in_time_zone.utc
          assert_equal Time.utc(2020, month, 1) - expected.minutes, Date.new(2020, month, 1).in_time_zone.utc
        end
      end
    end
  end

  test "every accepted fixed clock fits the bridge, including summer at the eastern boundary" do
    [-840, 0, 840, 841, 900].each do |minutes|
      name = MemberClock.fixed_name(minutes)
      assert MemberClock.valid?(name)
      fields = MemberClock.transfer(name)
      assert_includes(-840..840, fields.fetch("offset"))
      assert_equal name, MemberClock.from_transfer(fields)
    end
    refute MemberClock.valid?("UTC-14:01")
    assert_equal "UTC+00:00", MemberClock.from_transfer("offset" => -60, "dst" => 2, "dst_active" => 1)
  end

  test "a regional zone observes daylight changes and retains Rails aliases" do
    %w[Madrid Europe/Madrid Antarctica/Troll].each do |zone|
      assert MemberClock.valid?(zone)
      assert_equal zone, MemberClock.from_transfer(MemberClock.transfer(zone))
    end
    Time.use_zone(MemberClock.resolve("Madrid")) do
      assert_equal 3600, Time.utc(2026, 1, 1).in_time_zone.utc_offset
      assert_equal 7200, Time.utc(2026, 7, 1).in_time_zone.utc_offset
    end
    assert_nil MemberClock.from_transfer("zone" => "Imaginary/City")
    assert_nil MemberClock.from_transfer("offset" => 270, "dst" => 2)
    %w[UTC+16:00 UTC-15:05 UTC-05:61 UTC+3:00].each { |zone| refute MemberClock.valid?(zone) }
  end
end
