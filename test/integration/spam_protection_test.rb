require "test_helper"

class SpamProtectionTest < ActionDispatch::IntegrationTest
  include ActionMailer::TestHelper

  setup do
    @registration_override = ENV.delete("RUBYBOARD_REGISTRATION")
    @owner = create_member(name: "Owner", role: "owner")
    @writer = create_member(name: "Writer")
    @forum = Category.create!(name: "Club").forums.create!(name: "General")
    @topic = @forum.start_topic(@owner, "Meetup", "Welcome")
    @settings = SpamSetting.current
  end

  teardown do
    ENV["RUBYBOARD_REGISTRATION"] = @registration_override
  end

  test "only owners configure extra protection, with validation and optimistic locking" do
    get admin_spam_settings_path
    assert_redirected_to new_session_path
    sign_in(@writer)
    get admin_spam_settings_path
    assert_response :forbidden
    patch admin_spam_settings_path, params: { revision: "new", spam_setting: { enabled: "0" } }
    assert_response :forbidden
    delete session_path
    sign_in(@owner)
    get admin_spam_settings_path
    assert_response :success
    assert_select "input[name='spam_setting[new_member_links]'][value='2']"
    assert_select "input[name='spam_setting[signup_honeypot]'][checked]"
    assert_select "a[href=?]", registration_settings_path
    assert_select "a[href=?]", post_reviews_path(filter: "flagged")
    [ { signup_attempts: "bad" }, { new_member_days: -1 }, { email_domains: "https://bad.example" }, { phrases: "a" } ].each do |attrs|
      patch admin_spam_settings_path, params: { revision: "new", spam_setting: attrs }
      assert_response :unprocessable_content
      assert_select ".alert"
      assert_empty SpamSetting.all
    end
    patch admin_spam_settings_path, params: { revision: "new", spam_setting: { enabled: "0", domains: " Spam.Example\nspam.example", phrases: " BUY   NOW " } }
    assert_redirected_to admin_spam_settings_path
    assert_equal ["spam.example"], SpamSetting.current.domain_rules
    assert_equal ["buy now"], SpamSetting.current.phrase_rules
    assert_not SpamSetting.current.enabled?
    patch admin_spam_settings_path, params: { revision: "new", spam_setting: { enabled: "1" } }
    assert_response :conflict
    assert_not SpamSetting.current.enabled?
  end

  test "registration remains accessible and honeypots preserve invitations and daily quota" do
    RegistrationSetting.configure!("automatic", daily_limit: 2)
    get new_registration_path
    assert_select "div[hidden] input[name=registration_note][tabindex='-1'][autocomplete=off]"
    assert_select "iframe", count: 0
    assert_no_difference ["Member.count", "RegistrationCount.used"] do
      post registration_path, params: credentials.merge(registration_note: "robot")
      assert_response :unprocessable_content
      post registration_path, params: credentials.merge(registration_note: ["robot"])
      assert_response :unprocessable_content
    end
    assert_equal 2, count("registration", "honeypot")
    post registration_path, params: credentials.merge(registration_note: "")
    assert_redirected_to new_session_path
    assert_equal 1, RegistrationCount.used

    RegistrationSetting.configure!("open")
    _, link = Invitation.issue!("visitor@example.test")
    assert_no_difference "Member.count" do
      post registration_path, params: credentials.merge(name: "Visitor", token: link, registration_note: "robot")
      assert_response :unprocessable_content
      assert Invitation.for_token(link)
      assert_select "input[name=token][value=?]", link
      assert_no_emails do
        post verification_path, params: { email: "else@example.test", registration_note: "robot" }
      end
    end
    @settings.update!(signup_honeypot: false)
    get new_registration_path(token: link)
    assert_select "input[name=registration_note]", count: 0
    post registration_path, params: credentials.merge(name: "Visitor", token: link, registration_note: "robot")
    assert_redirected_to new_session_path
  end

  test "email domain rules match public requests and old public links but owner invitations work" do
    _, unsigned = Invitation.issue!("guest@sub.spam.example")
    _, staff = Invitation.issue!("welcome@spam.example", inviter: @owner)
    @settings.update!(email_domains: "Spam.Example")
    assert_no_emails do
      post verification_path, params: { email: "new@sub.spam.example" }
    end
    assert_redirected_to new_registration_path
    assert_no_difference "Member.count" do
      post registration_path, params: credentials.merge(token: unsigned)
      assert_response :unprocessable_content
      assert Invitation.for_token(unsigned)
    end
    assert_equal 2, count("registration", "email_domain")
    assert_emails 1 do
      post verification_path, params: { email: "new@notspam.example" }
    end
    post registration_path, params: credentials.merge(token: staff)
    assert_redirected_to new_session_path
  end

  test "signup throttle shares both public submission paths and expires" do
    @settings.update!(signup_attempts: 2)
    assert_emails 1 do
      post verification_path, params: { email: "first@example.test" }
    end
    RegistrationSetting.configure!("automatic")
    post registration_path, params: credentials
    assert_redirected_to new_session_path
    assert_no_difference "Member.count" do
      post registration_path, params: credentials.merge(name: "Extra")
      assert_response :too_many_requests
      assert_equal "600", response.headers["Retry-After"]
    end
    assert_equal 1, count("registration", "signup_rate")
    travel 10.minutes + 1.second do
      post registration_path, params: credentials.merge(name: "Later")
      assert_redirected_to new_session_path
    end
  end

  test "link-heavy posts and local rules enter scoped review while normal drafts and replies work" do
    @settings.update!(domains: "spam.example", phrases: "Get rich quickly")
    sign_in(@writer)
    post topic_posts_path(@topic), params: { body: "A normal reply with https://notspam.example/", submission_key: SecureRandom.uuid }
    assert_response :see_other
    assert_empty PostReview.all
    input = { body: "Three references https://one.example https://two.example https://three.example", submission_key: SecureRandom.uuid }
    assert_no_difference %w[Post.count Alert.count PostReview.count] do
      post topic_posts_path(@topic), params: input.merge(intent: "preview")
      assert_response :success
      post topic_posts_path(@topic), params: input.merge(intent: "save")
      assert_redirected_to drafts_path
    end
    input[:draft_version] = Draft.sole.version
    assert_no_difference %w[Post.count Alert.count] do
      assert_difference "PostReview.count", 1 do
        2.times do
          post topic_posts_path(@topic), params: input
          assert_redirected_to my_submissions_path
        end
      end
    end
    item = PostReview.sole
    assert_equal "links", item.spam_signal
    assert_equal 1, count("post_review", "links")
    assert_empty Draft.all
    outside = open_session
    outside.get topic_path(@topic)
    outside.assert_not_includes outside.response.body, "Three references"
    staff = open_session
    staff.sign_in(@owner)
    staff.get post_reviews_path
    staff.assert_includes staff.response.body, "New member link limit"
    staff.patch post_review_path(item), params: { decision: "approved", reason: "Useful references" }
    assert_equal "approved", item.reload.decision
    assert_equal input[:body], Post.find(item.post_id).body
    link_post = Post.find(item.post_id)
    patch post_path(link_post), params: { body: input[:body] + " and a correction", revision_number: 0, markup: "markdown" }
    assert_response :see_other
    # The approved links may stay, but replacing one with a listed domain is blocked.
    patch post_path(link_post), params: { body: input[:body].sub("one.example", "sub.spam.example"), revision_number: 1, markup: "markdown" }
    assert_response :unprocessable_content
    assert_equal 1, count("post_edit", "domain")
    assert_not_includes link_post.reload.body, "spam.example"
    @writer.update!(created_at: 20.days.ago)
    post forum_topics_path(@forum), params: { body_title: "Get  RICH quickly", body: "Spam phrase in title", submission_key: SecureRandom.uuid }
    assert_redirected_to my_submissions_path
    assert_equal "phrase", PostReview.pending.sole.spam_signal
  end

  test "new accounts graduate after visible contributions or age and repeat posts are reviewed" do
    sign_in(@writer)
    text = "Here are the directions to the public meeting place for our club."
    post topic_posts_path(@topic), params: { body: text, submission_key: SecureRandom.uuid }
    assert_response :see_other
    travel 2.minutes do
      post topic_posts_path(@topic), params: { body: text.upcase, submission_key: SecureRandom.uuid }
      assert_redirected_to my_submissions_path
      assert_equal "repeat", PostReview.pending.sole.spam_signal
      patch withdraw_post_review_path(PostReview.pending.sole)
      assert_redirected_to my_submissions_path
    end
    assert @settings.newcomer?(@writer)
    2.times { |i| @topic.posts.create!(member: @writer, body: "Contribution #{i}") }
    assert_not @settings.newcomer?(@writer)
    post topic_posts_path(@topic), params: { body: "https://a.example https://b.example https://c.example", submission_key: SecureRandom.uuid }
    assert_response :see_other
    assert_empty PostReview.pending
    old = create_member(name: "Old", created_at: 7.days.ago)
    assert_not @settings.newcomer?(old)
  end

  test "flagged photos do not publish partial posts and flagged signatures can be corrected" do
    @settings.update!(phrases: "bad phrase")
    sign_in(@writer)
    image = Rack::Test::UploadedFile.new(Rails.root.join("test/fixtures/files/landscape.png"), "image/png")
    assert_no_difference %w[Post.count PostImage.count PostReview.count Alert.count Submission.count] do
      post topic_posts_path(@topic), params: { body: "The bad phrase", submission_key: SecureRandom.uuid, image: image, alt_text: "Landscape" }
      assert_response :unprocessable_content
      assert_select "#body", text: "The bad phrase"
    end
    assert_equal 1, count("image_post", "phrase")
    patch profile_path, params: { member: { signature: "The bad phrase" } }
    assert_response :unprocessable_content
    assert_equal 1, count("profile", "phrase")
    assert_nil @writer.reload.signature
    patch profile_path, params: { member: { signature: "Enjoy the outdoors" } }
    assert_redirected_to member_path(@writer)
    assert_equal "Enjoy the outdoors", @writer.reload.signature
  end

  test "new member PM limits count introductions and keep legitimate replies, copies and retries controlled" do
    peer1 = create_member(name: "Peer1")
    peer2 = create_member(name: "Peer2")
    peer3 = create_member(name: "Peer3")
    @settings.update!(new_contact_limit: 1)
    # Pre-existing conversation does not charge a new contact slot.
    PrivateMessage.deliver!(peer1, @writer.id, body: "Hello", key: SecureRandom.hex(16))
    PrivateMessage.deliver!(@writer, peer1.id, body: "Reply", key: SecureRandom.hex(16))
    key = SecureRandom.hex(16)
    first = PrivateMessage.deliver!(@writer, peer2.id, body: "Hello #2", key: key)
    assert_equal first, PrivateMessage.deliver!(@writer, peer2.id, body: "Hello #2", key: key)
    assert_raises(SpamProtection::Blocked) { PrivateMessage.deliver!(@writer, peer3.id, body: "Hello #3", key: SecureRandom.hex(16)) }
    assert_equal 1, count("message", "contacts")
    @settings.update!(new_contact_limit: 0)
    travel 2.minutes do
      body = "A long generic promotional message to several different people"
      [peer1, peer2].each { |peer| PrivateMessage.deliver!(@writer, peer.id, body: body, key: SecureRandom.hex(16)) }
      assert_raises(SpamProtection::Blocked) { PrivateMessage.deliver!(@writer, peer3.id, body: body.upcase, key: SecureRandom.hex(16)) }
      assert_equal 1, count("message", "repeat")
    end
    @settings.update!(enabled: false)
    assert_difference "PrivateMessage.count", 1 do
      PrivateMessage.deliver!(@writer, peer3.id, body: "https://a.example https://b.example https://c.example", key: SecureRandom.hex(16))
    end
    sign_in(@owner)
    get admin_spam_settings_path
    assert_response :success
    assert_includes response.body, "New conversation limit"
    assert_includes response.body, "Repeated submission"
    assert_not_includes response.body, "promotional message"
    assert_not_includes response.body, "Peer3"
  end

  test "chat honors local rules, newcomer speed and link limits without affecting owner activity" do
    room = BoardExtension.install!(BoardExtension.sample("live-chat"))
    room.switch!(true)
    @settings.update!(new_chat_limit: 2, domains: "spam.example")
    sign_in(@writer)
    assert_no_difference "ChatLine.count" do
      post room_lines_path(room), params: { body: "https://spam.example/path" }, xhr: true
      assert_response :unprocessable_content
      post room_lines_path(room), params: { body: "https://a.example https://b.example https://c.example" }, xhr: true
      assert_response :unprocessable_content
    end
    2.times do |i|
      post room_lines_path(room), params: { body: "Line #{i}" }, xhr: true
      assert_response :no_content
    end
    post room_lines_path(room), params: { body: "Line 2" }, xhr: true
    assert_response :unprocessable_content
    assert_equal 1, count("chat", "chat_rate")
    assert_equal 1, count("chat", "links")
    assert_equal 1, count("chat", "domain")
    travel 61.seconds do
      post room_lines_path(room), params: { body: "Line 3" }, xhr: true
      assert_response :no_content
    end
    assert_difference "ChatLine.count", 3 do
      3.times { |i| ChatLine.publish!(room, @owner, "Owner #{i} https://spam.example/") }
    end
  end

  private

  def credentials
    { name: "Joiner", password: "a good passphrase", password_confirmation: "a good passphrase" }
  end

  def count(surface, signal)
    SpamActivity.recent.where(surface: surface, signal: signal).sum(:total)
  end
end
