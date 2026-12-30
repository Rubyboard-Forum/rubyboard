require "test_helper"

class SubmissionRaceTest < ActionDispatch::IntegrationTest
  self.use_transactional_tests = false

  setup do
    suffix = SecureRandom.hex(5)
    @reader = create_member(name: "Writer#{suffix}")
    @category = Category.create!(name: "Club #{suffix}")
    @forum = @category.forums.create!(name: "Introductions")
    @topic = @forum.start_topic(@reader, "Hello", "First post")
    @data = { submission_key: SecureRandom.uuid, body: "A new message" }
  end

  teardown do
    Submission.where(member: @reader).delete_all
    Post.where(member: @reader).delete_all
    Topic.where(forum: @forum).delete_all
    @forum.destroy!
    @category.destroy!
    @reader.destroy!
  end

  test "independent concurrent replies both survive" do
    assert_difference "Post.count", 2 do
      results = simultaneous(topic_posts_path(@topic), [@data, @data.merge(submission_key: SecureRandom.uuid, body: "Another")])
      assert_equal [303, 303], results.map(&:status)
      assert_equal 2, results.map(&:location).uniq.size
    end
    assert_equal 3, @topic.posts.count
  end

  test "a double click sends one reply and returns the same link" do
    assert_difference "Post.count" do
      results = simultaneous(topic_posts_path(@topic), [@data, @data])
      assert_equal [303, 303], results.map(&:status)
      assert_equal 1, results.map(&:location).uniq.size
    end
  end

  test "a double click starts only one new discussion" do
    data = @data.merge(body_title: "Another discussion")
    assert_difference ["Post.count", "Topic.count"] do
      results = simultaneous(forum_topics_path(@forum), [data, data])
      assert_equal [303, 303], results.map(&:status)
      assert_equal 1, results.map(&:location).uniq.size
    end
  end

  private

  def simultaneous(path, submissions)
    ready = Queue.new
    start = Queue.new
    browsers = submissions.map do
      browser = open_session
      browser.sign_in(@reader)
      browser
    end
    workers = browsers.zip(submissions).map do |browser, data|
      Thread.new do
        ready.push(true)
        start.pop
        browser.post path, params: data
        browser.response
      end
    end
    workers.size.times { ready.pop }
    workers.size.times { start.push(true) }
    workers.map(&:value)
  end
end
