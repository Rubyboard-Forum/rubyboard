require "test_helper"

class AccountMailAttemptTest < ActiveSupport::TestCase
  setup do
    @start = Time.utc(2031, 2, 12, 23, 58)
    travel_to @start
  end

  test "plus tags, case and Gmail aliases share limits without merging unrelated dotted addresses" do
    reserve("R.e.A.der+list@googlemail.com")
    assert_blocked("reader@gmail.com", source: "192.0.2.2")
    reserve("Reader+list@example.test")
    assert_blocked("reader@example.test")
    reserve("r.eader@example.test")
    assert_equal 3, AccountMailAttempt.count
  end

  test "a cooldown and rolling limits still apply across midnight and cache resets" do
    address = "reader@example.test"
    [0, 60, 120].each do |second|
      travel_to @start + second
      reserve(address)
      Rails.cache.clear
      travel 59.seconds
      assert_blocked(address)
    end
    travel_to @start + 599
    assert_blocked(address)
    [600, 660, 720].each do |second|
      travel_to @start + second
      reserve(address)
    end
    travel_to @start + 24.hours - 1
    assert_blocked(address)
    travel_to @start + 24.hours
    reserve(address)
    assert_equal 6, AccountMailAttempt.count
    travel 25.hours
    reserve(address)
    assert_equal 1, AccountMailAttempt.count
  end

  test "a source includes mapped IPv4 addresses and the whole IPv6 household" do
    10.times do |index|
      reserve("reader#{index}@example.test")
      reserve("club#{index}@example.test", source: "2001:db8:0:1::#{index}")
    end
    assert_blocked("other@example.test", source: "::ffff:192.0.2.1")
    assert_blocked("else@example.test", source: "2001:db8:0:1:aaa::1")
    reserve("else@example.test", source: "2001:db8:0:2::1")
  end

  test "signed-in senders keep a single allowance across networks" do
    owner = create_member(role: "owner")
    4.times do |burst|
      10.times do |n|
        reserve("person#{burst}-#{n}@example.test", source: "192.0.2.#{n + 1}", sender: owner)
      end
      assert_blocked("next@example.test", source: "192.0.2.80", sender: owner)
      travel 10.minutes
    end
    assert_blocked("next@example.test", source: "192.0.2.90", sender: owner)
    reserve("next@example.test", source: "192.0.2.90")
  end

  test "rotating destinations does not bypass the per-network day limit" do
    4.times do |burst|
      10.times { |n| reserve("person#{burst}-#{n}@example.test") }
      travel 10.minutes
    end
    assert_blocked("next@example.test")
    reserve("next@example.test", source: "192.0.2.2")
  end

  test "the daily board limit is independent of the source and monthly budget" do
    250.times do |n|
      travel 10.minutes if n.positive? && (n % 30).zero?
      reserve("guest#{n}@example.test", source: "192.0.2.#{1 + n}")
    end
    travel 10.minutes
    assert_blocked("one-more@example.test", source: "192.0.2.251")
    travel_to @start + 24.hours
    reserve("one-more@example.test", source: "192.0.2.251")
  end

  test "only keyed fingerprints are stored and a permit works once for the exact envelope" do
    email = "reader+forum@example.test"
    permit = reserve(email, sender: create_member(role: "owner"))
    values = AccountMailAttempt.sole.attributes.values_at("recipient_key", "sender_key", "source_key")
    values.each { |value| assert_match(/\A[a-f0-9]{64}\z/, value) }
    refute_includes values, Digest::SHA256.hexdigest("reader@example.test")
    assert_raises(AccountMailAttempt::Blocked) { permit.use!(["reader@example.test"]) }
    assert_raises(AccountMailAttempt::Blocked) { permit.use!([email, "extra@example.test"]) }
    permit.use!([email])
    assert_raises(AccountMailAttempt::Blocked) { permit.use!([email]) }
  end

  test "invalid request sources cannot reserve a delivery" do
    [nil, "", "invalid", "192.0.2.1/24"].each { |ip| assert_blocked("reader@example.test", source: ip) }
    assert_empty AccountMailAttempt.all
  end

  private

  def reserve(email, source: "192.0.2.1", sender: nil)
    AccountMailAttempt.reserve!(email: email, source: source, sender: sender)
  end

  def assert_blocked(email, **options)
    assert_raises(AccountMailAttempt::Blocked) { reserve(email, **options) }
  end
end
