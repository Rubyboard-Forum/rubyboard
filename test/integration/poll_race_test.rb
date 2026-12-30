require "test_helper"

class PollRaceTest < ActionDispatch::IntegrationTest
  self.use_transactional_tests = false

  setup do
    suffix = SecureRandom.hex(5)
    @reader = create_member(name: "Voter#{suffix}")
    @category = Category.create!(name: "Club #{suffix}")
    @forum = @category.forums.create!(name: "Talk")
    @topic = @forum.start_topic(@reader, "Meetup", "Pick a day")
    @poll = Poll.create!(topic: @topic, member: @reader, question: "When?", options: %w[Saturday Sunday])
  end

  teardown do
    Post.where(topic: @topic).delete_all
    @topic.destroy!
    @forum.destroy!
    @category.destroy!
    @reader.destroy!
  end

  test "simultaneous votes from two devices on one account count once" do
    start = Queue.new
    path = poll_votes_path(@topic)
    workers = [1, 2].map do |choice|
      browser = open_session
      browser.sign_in(@reader)
      Thread.new do
        start.pop
        browser.post path, params: { choice: choice }
        browser.response.status
      end
    end
    workers.size.times { start.push(true) }
    assert_equal [303, 303], workers.map(&:value)
    assert_equal @reader, @poll.votes.sole.member
  end
end
