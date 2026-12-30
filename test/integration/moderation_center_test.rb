require "test_helper"

class ModerationCenterTest < ActionDispatch::IntegrationTest
  setup do
    @owner = create_member(name: "Host", role: "owner")
    @moderator = create_member(name: "Steward")
    @second = create_member(name: "Guide")
    @writer = create_member(name: "Writer")
    category = Category.create!(name: "Club")
    @forum = category.forums.create!(name: "Workshop", access_mode: "public")
    @other = category.forums.create!(name: "Private archive", access_mode: "staff")
    @group = Group.create!(name: "Moderators")
    @group.members << [@moderator, @second]
    @grant = @forum.forum_grants.create!(group: @group, audience: "group", can_view: true, can_read: true, can_moderate: true)
    @topic = @forum.start_topic(@writer, "Workshop discussion", "Useful old contribution")
    @old = @topic.posts.first
    @old.update_column(:created_at, 2.years.ago)
    @private_post = @other.start_topic(@writer, "Private title", "Private evidence").posts.first
  end

  test "hub and queues are scoped and ordinary members cannot reach the tools" do
    PostReview.hold!(@writer, @forum, Composition.new(@writer, @forum, { body_title: "New", body: "Hello" }))
    ModerationEvent.record!(actor: @owner, action: :hide_post, target: @private_post, forum: @other, reason: "Private reason")
    get moderation_center_path
    assert_redirected_to new_session_path
    sign_in(@writer)
    [moderation_center_path, spam_cleanup_path, spam_cleanup_batches_path].each do |path|
      get path
      assert_response :forbidden
    end
    delete session_path
    sign_in(@moderator)
    get moderation_center_path
    assert_response :success
    assert_select "h1", "Moderation center"
    assert_select "a[href=?]", post_reviews_path
    assert_select "a[href=?]", moderation_reports_path
    assert_select "a[href=?]", moderation_log_path
    assert_select "a[href=?]", forum_bans_path
    assert_select "a[href=?]", forum_path(@forum)
    assert_select "a[href=?]", message_reports_path, count: 0
    assert_not_includes response.body, "Private archive"
    assert_not_includes response.body, "Private reason"
    assert_select ".mod-count", text: "1"
  end

  test "delete twenty selected spam posts and restore the exact batch from a second mod account" do
    spam = 20.times.map { |i| @topic.posts.create!(member: @writer, body: "Spam offer #{i}") }
    sign_in(@moderator)
    get topic_path(@topic)
    assert_select "a[href=?]", spam_cleanup_path(member_id: @writer.id)
    get member_path(@writer)
    assert_select "a[href=?]", spam_cleanup_path(member_id: @writer.id)
    get spam_cleanup_path(member_name: @writer.name)
    assert_select "input[name='ids[]']", count: 21
    assert_not_includes response.body, "Private title"
    token = select_posts(spam.map(&:id))
    assert_not_includes response.body, "Useful old contribution"
    assert_select "h1", "Delete 20 posts?"
    assert_no_difference "Post.with_removed.count" do
      assert_difference "Post.count", -20 do
        post spam_cleanup_path, params: { token: token, reason: "Spam offers" }
        assert_redirected_to spam_cleanup_batch_path(SpamCleanupBatch.sole)
      end
    end
    receipt = SpamCleanupBatch.sole
    assert_equal 20, receipt.items.count
    assert_equal 20, ModerationEvent.where(action: "hide_post").count
    assert_not_includes receipt.events.first.reason_before_type_cast, "Spam offers"
    assert Post.exists?(@old.id)
    assert Post.exists?(@private_post.id)
    assert_equal 0, PostSearch.new(nil, q: "Spam offer").count

    delete session_path
    sign_in(@second)
    get moderation_log_path
    assert_select "a[href=?]", spam_cleanup_batch_path(receipt)
    get spam_cleanup_batch_path(receipt)
    assert_select "input[type=submit][value=?]", "Restore 20 posts"
    assert_difference "Post.count", 20 do
      patch undo_spam_cleanup_batch_path(receipt), params: { reason: "Cleared after review" }
      assert_redirected_to spam_cleanup_batch_path(receipt)
    end
    assert_equal @second, receipt.reload.undone_by
    assert_equal 20, ModerationEvent.where(action: "restore_post", actor: @second).count
    assert_equal 20, PostSearch.new(nil, q: "Spam offer").count
    assert_no_difference "ModerationEvent.count" do
      patch undo_spam_cleanup_batch_path(receipt), params: { reason: "Replay" }
      assert_match(/changed/, flash[:alert])
    end
  end

  test "selection cannot add unchecked foreign IDs or change destination before deletion" do
    first = @topic.posts.create!(member: @writer, body: "Spam")
    second_topic = @forum.start_topic(@writer, "Another discussion", "Spam again")
    second = second_topic.posts.first
    sign_in(@moderator)
    get spam_cleanup_path(member_id: @writer.id)
    list = css_select("input[name=list_token]").first["value"]
    [[first.id, @private_post.id], [first.id, first.id], []].each do |ids|
      post spam_cleanup_selection_path, params: { ids: ids, list_token: list }
      assert_redirected_to spam_cleanup_path
    end
    token = select_posts([first.id, second.id], list: list)
    TopicTransfer.new(@owner, second_topic, operation: "move", forum_id: @other.id, confirm: "1",
      reason: "Reorganise", revision: TopicTransfer.revision(second_topic)).apply!
    assert_no_difference %w[Post.count SpamCleanupBatch.count ModerationEvent.count] do
      post spam_cleanup_path, params: { token: token, reason: "Old selection" }
      assert_match(/selection changed/, flash[:alert])
      assert_not_includes response.body, "Private archive"
    end
  end

  test "cleanup reviews show only visible photos and published file counts with post links" do
    media_post = @topic.posts.create!(member: @writer, body: "Imported attachment post")
    media_post.update_column(:body, "")
    2.times { PostImage.create!(post: media_post, member: @writer, alt_text: "Private photo description", jpeg: "photo bytes") }
    published = PostAttachment.hold!(media_post, "Published filename.txt", "published payload")
    published.review!(@owner, token: published.review_token, release: true)
    PostAttachment.hold!(media_post, "Held filename.txt", "held payload")
    PostAttachment.hold!(@old, "Held only.txt", "held only payload")
    hidden = @topic.posts.create!(member: @writer, body: "Hidden evidence")
    [@private_post, hidden].each do |entry|
      PostImage.create!(post: entry, member: @writer, alt_text: "Excluded photo", jpeg: "excluded photo bytes")
      file = PostAttachment.hold!(entry, "Excluded filename.txt", "excluded payload")
      file.review!(@owner, token: file.review_token, release: true)
    end
    hidden.update_column(:removed_at, Time.current)

    sign_in(@moderator)
    assert_media_queries { get spam_cleanup_path(member_id: @writer.id) }
    assert_response :success
    assert_select "input[name='ids[]']", count: 2
    assert_select ".cleanup-media", text: "2 photos · 1 published attachment", count: 1
    assert_select "a[href=?]", post_path(media_post), text: "Open post"
    assert_not_includes response.body, "Private evidence"
    assert_not_includes response.body, "Hidden evidence"
    assert_not_includes response.body, "Held filename.txt"
    assert_media_queries { select_posts([media_post.id, @old.id]) }
    assert_select ".cleanup-media", text: "2 photos · 1 published attachment", count: 1
    assert_select "a[href=?]", post_path(media_post), text: "Open post"
    assert_select "a[href=?]", post_path(@old), text: "Open post"
    assert_not_includes response.body, "Private evidence"
    assert_not_includes response.body, "Hidden evidence"
    ["Published filename.txt", "Held filename.txt", "Excluded filename.txt", "Held only.txt", "Private photo description"].each do |description|
      assert_not_includes response.body.downcase, description.downcase
    end
    assert_not_includes response.body, "photo bytes"
    assert_not_includes response.body, "published payload"

    @moderator.update!(locale: "es-ES")
    get spam_cleanup_path(member_id: @writer.id)
    assert_select ".cleanup-media", text: "2 fotos · 1 archivo adjunto publicado", count: 1
    assert_select "a[href=?]", post_path(media_post), text: "Abrir mensaje"
    select_posts([media_post.id])
    assert_select ".cleanup-media", text: "2 fotos · 1 archivo adjunto publicado", count: 1
    assert_select "a[href=?]", post_path(media_post), text: "Abrir mensaje"
  end

  test "cleanup must be reviewed again after an attachment is published or replaced" do
    file = PostAttachment.hold!(@old, "First file.txt", "first")
    replacement = PostAttachment.hold!(@old, "Second file.txt", "second")
    sign_in(@moderator)
    get spam_cleanup_path(member_id: @writer.id)
    list = css_select("input[name=list_token]").first["value"]
    token = select_posts([@old.id])
    assert_select ".cleanup-media", count: 0
    file.review!(@owner, token: file.review_token, release: true)
    post spam_cleanup_selection_path, params: { ids: [@old.id], list_token: list }
    assert_redirected_to spam_cleanup_path
    assert_no_difference %w[Post.count SpamCleanupBatch.count ModerationEvent.count] do
      post spam_cleanup_path, params: { token: token, reason: "Unreviewed publication" }
      assert_redirected_to spam_cleanup_path
      assert_match(/selection changed/, flash[:alert])
    end
    get spam_cleanup_path(member_id: @writer.id)
    token = select_posts([@old.id])
    assert_select ".cleanup-media", text: "0 photos · 1 published attachment", count: 1
    assert_no_difference %w[Post.count SpamCleanupBatch.count ModerationEvent.count] do
      post spam_cleanup_path, params: { token: token, reason: "" }
      assert_response :unprocessable_content
      assert_select ".cleanup-media", text: "0 photos · 1 published attachment", count: 1
      assert_select "a[href=?]", post_path(@old), text: "Open post"
    end
    token = css_select("input[name=token]").first["value"]
    file.review!(@owner, token: file.review_token, release: false)
    replacement.review!(@owner, token: replacement.review_token, release: true)
    assert_no_difference %w[Post.count SpamCleanupBatch.count ModerationEvent.count] do
      post spam_cleanup_path, params: { token: token, reason: "Unreviewed replacement" }
      assert_redirected_to spam_cleanup_path
      assert_match(/selection changed/, flash[:alert])
    end
    assert Post.exists?(@old.id)
  end

  test "only reviewers with all original forum rights see receipts and undo cannot reverse a later decision" do
    second_forum = @forum.category.forums.create!(name: "Garden", access_mode: "public")
    second_grant = second_forum.forum_grants.create!(group: @group, audience: "group", can_view: true, can_read: true, can_moderate: true)
    one = @topic.posts.create!(member: @writer, body: "Spam here")
    two = second_forum.start_topic(@writer, "Spam there", "Offer").posts.first
    sign_in(@moderator)
    get spam_cleanup_path(member_id: @writer.id)
    token = select_posts([one.id, two.id])
    post spam_cleanup_path, params: { token: token, reason: "Spam" }
    receipt = SpamCleanupBatch.sole
    second_grant.destroy!
    get spam_cleanup_batch_path(receipt)
    assert_response :not_found
    patch undo_spam_cleanup_batch_path(receipt), params: { reason: "Forged" }
    assert_response :not_found
    get spam_cleanup_batches_path
    assert_select "a[href=?]", spam_cleanup_batch_path(receipt), count: 0
    second_forum.forum_grants.create!(group: @group, audience: "group", can_view: true, can_read: true, can_moderate: true)
    hidden = Post.removed.find(two.id)
    restored = PostRemoval.change!(hidden, actor: @owner, reason: "Reviewed",
      revision: PostRemoval.revision(hidden), restore: true)
    PostRemoval.change!(restored, actor: @owner, reason: "New decision",
      revision: PostRemoval.revision(restored), restore: false)
    assert_no_difference %w[Post.count ModerationEvent.count] do
      patch undo_spam_cleanup_batch_path(receipt), params: { reason: "Old batch" }
      assert_match(/batch changed/, flash[:alert])
    end
    assert_nil receipt.reload.undone_at
    assert Post.removed.exists?(one.id)
    assert Post.removed.exists?(two.id)
  end

  private

  def assert_media_queries
    queries = []
    listener = ->(*args) do
      sql = args.last[:sql]
      queries << sql if sql.match?(/FROM "(?:post_images|post_attachments)"/)
    end
    ActiveSupport::Notifications.subscribed(listener, "sql.active_record") { yield }
    assert_equal 1, queries.grep(/FROM "post_images"/).size
    assert_equal 1, queries.grep(/FROM "post_attachments"/).size
    queries.each { |sql| refute_match(/"(?:jpeg|payload)"|"(?:post_images|post_attachments)"\.\*/, sql) }
  end

  def select_posts(ids, list: css_select("input[name=list_token]").first["value"])
    post spam_cleanup_selection_path, params: { ids: ids, list_token: list }
    assert_response :success
    css_select("input[name=token]").first["value"]
  end
end
