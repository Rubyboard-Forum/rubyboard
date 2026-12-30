require "test_helper"

class ReviewWithdrawalRaceTest < ActionDispatch::IntegrationTest
  self.use_transactional_tests = false

  setup do
    suffix = SecureRandom.hex(5)
    @author = create_member(name: "Author#{suffix}")
    @owner = create_member(name: "Owner#{suffix}", role: "owner")
    @category = Category.create!(name: "Club #{suffix}")
    @forum = @category.forums.create!(name: "Introductions")
    input = { body_title: "Hello", body: "A first post", submission_key: SecureRandom.uuid }
    @review = PostReview.hold!(@author, @forum, Composition.new(@author, @forum, input))
  end

  teardown do
    Draft.where(member: @author).delete_all
    PostReview.where(member: @author).delete_all
    Submission.where(member: @author).delete_all
    Post.where(member: @author).delete_all
    Topic.where(forum: @forum).delete_all
    @forum.destroy!
    @category.destroy!
    @author.destroy!
    @owner.destroy!
  end

  test "simultaneous withdrawal and approval have exactly one winner" do
    race_with_approval(withdraw_post_review_path(@review))
    assert_empty Draft.where(member: @author)
  end

  test "simultaneous draft recovery and approval never leave a published copy and a draft" do
    race_with_approval(recover_post_review_path(@review))
    drafts = Draft.where(member: @author)
    if @review.decision == "withdrawn"
      assert_equal "A first post", drafts.sole.body
    else
      assert_empty drafts
    end
  end

  private

  def race_with_approval(path)
    member = open_session
    member.sign_in(@author)
    owner = open_session
    owner.sign_in(@owner)
    ready = Queue.new
    start = Queue.new
    actions = [
      -> { member.patch path; member.response.status },
      -> { owner.patch post_review_path(@review), params: { decision: "approved", reason: "Legitimate" }; owner.response.status }
    ]
    workers = actions.map do |action|
      Thread.new do
        ready.push(true)
        start.pop
        action.call
      end
    end
    workers.size.times { ready.pop }
    workers.size.times { start.push(true) }
    withdrawal, approval = workers.map(&:value)
    assert_equal [303, 404], [withdrawal, approval].sort
    @review.reload
    assert_nil @review.payload
    if approval == 303
      assert_equal "approved", @review.decision
      assert_equal 1, Post.where(member: @author).count
      assert_equal 1, Submission.where(member: @author).count
    else
      assert_equal "withdrawn", @review.decision
      assert_equal 0, Post.where(member: @author).count
      assert_equal 0, Submission.where(member: @author).count
    end
  end
end
