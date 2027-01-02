require "test_helper"

class ReadMarkRaceTest < ActionDispatch::IntegrationTest
  self.use_transactional_tests = false

  test "simultaneous visits to different pages preserve the higher read position" do
    suffix = SecureRandom.hex(5)
    reader = create_member(name: "Reader#{suffix}")
    category = Category.create!(name: "Archive #{suffix}")
    forum = category.forums.create!(name: "Introductions")
    topic = forum.start_topic(reader, "Hello", "First post")
    10.times { topic.posts.create!(member: reader, body: "Another post") }
    browsers = [open_session, open_session]
    browsers.each { |browser| browser.sign_in(reader) }
    ready = Queue.new
    start = Queue.new
    requests = browsers.each_with_index.map do |browser, index|
      Thread.new do
        ready.push(true)
        start.pop
        browser.finish_reading(topic, topic.posts.limit(index.zero? ? 4 : 11))
        browser.response.status
      end
    end
    2.times { ready.pop }
    2.times { start.push(true) }
    assert_equal [204, 204], requests.map(&:value)
    assert_equal topic.posts.last.id, reader.read_marks.sole.post_id
  ensure
    ReadMark.where(member: reader).delete_all if reader
    Post.where(topic: topic).delete_all if topic
    topic&.destroy!
    forum&.destroy!
    category&.destroy!
    reader&.destroy!
  end
end
