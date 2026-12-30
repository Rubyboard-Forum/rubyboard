require "test_helper"

class PostFlagsTest < ActionDispatch::IntegrationTest
  setup do
    @owner = create_member(name: "Host", role: "owner")
    @moderator = create_member(name: "Steward")
    @peer = create_member(name: "Guide")
    @author = create_member(name: "Writer", signature: "Signature from Writer")
    @reader = create_member(name: "Reader")
    category = Category.create!(name: "Club")
    @forum = category.forums.create!(name: "Workshop", access_mode: "public")
    @elsewhere = category.forums.create!(name: "Garden", access_mode: "public")
    @private = category.forums.create!(name: "Archive", access_mode: "staff")
    group = Group.create!(name: "Workshop stewards")
    group.members << [@moderator, @peer]
    @grant = @forum.forum_grants.create!(group: group, audience: "group", can_view: true, can_read: true, can_moderate: true)
    @topic = @forum.start_topic(@reader, "Workshop discussion", "First post")
    @entry = @topic.posts.create!(member: @author, body: "A draft to review")
  end

  test "an audited individual lock blocks author changes and photos but permits staff edits and reading" do
    assert_not @entry.edit_locked?
    assert @entry.counted?
    assert @entry.show_signature?
    author = open_session
    author.sign_in(@author)
    author.get edit_post_path(@entry)
    author.assert_response :success
    author.post post_images_path(@entry), params: { image: photo, alt_text: "Workshop view" }
    author.assert_response :see_other
    image = PostImage.sole
    upload = photo
    pending_photo = PostImage.prepare!(@author, ActionDispatch::Http::UploadedFile.new(tempfile: upload.tempfile,
      filename: upload.original_filename, type: upload.content_type), "Prepared earlier")
    token = PostRemoval.revision(@entry.reload)
    sign_in(@moderator)
    get topic_path(@topic)
    assert_select "#post-#{@entry.id} a.post-edit-lock-action[href=?]", edit_post_edit_lock_path(@entry), text: "Lock author edits"
    get edit_post_edit_lock_path(@entry)
    assert_response :success
    assert_select "input[name=locked][value='1']"
    assert_select "input[name=revision][value=?]", token
    assert_select "a[href=?]", post_path(@entry), text: "Cancel"
    assert_difference "ModerationEvent.count", 1 do
      patch post_edit_lock_path(@entry), params: { revision: token, locked: "1", reason: "Preserve the reviewed contribution" }
      assert_response :see_other
    end
    assert @entry.reload.edit_locked?
    event = ModerationEvent.sole
    assert_equal ["lock_post_edit", @moderator.id, @forum.id, @entry.id, "Preserve the reviewed contribution"],
      event.values_at(:action, :actor_id, :forum_id, :target_id, :reason)
    get moderation_log_path(event_action: "lock_post_edit")
    assert_includes response.body, "Lock author edits"

    author.get topic_path(@topic)
    author.assert_select "#post-#{@entry.id} .post-edit-lock", "Author edits locked"
    author.assert_select "#post-#{@entry.id} a[href=?]", edit_post_path(@entry), count: 0
    author.assert_select "#post-#{@entry.id} a[href=?]", remove_post_path(@entry), count: 0
    author.assert_select "#post-#{@entry.id} .post-photo-add, #post-#{@entry.id} .post-photos form", count: 0
    author.get post_image_path(@entry, image)
    author.assert_response :success
    author.get edit_post_path(@entry)
    author.assert_response :forbidden
    author.assert_includes author.response.body, "Author edits are locked"
    author.patch post_path(@entry), params: { body: "Preview", revision_number: 0, intent: "preview" }
    author.assert_response :forbidden
    author.patch post_path(@entry), params: { body: "Attempted edit", revision_number: 0 }
    author.assert_response :forbidden
    author.get remove_post_path(@entry)
    author.assert_response :forbidden
    assert_no_difference %w[Post.count PostImage.count] do
      author.delete post_path(@entry), params: { revision_number: 0 }
      author.assert_response :forbidden
      author.post post_images_path(@entry), params: { image: photo, alt_text: "Another view" }
      author.assert_response :forbidden
      author.delete post_image_path(@entry, image)
      author.assert_response :forbidden
    end
    assert_equal "A draft to review", @entry.reload.body
    assert_no_difference "PostImage.count" do
      assert_raises(ForumWrite::Forbidden) { pending_photo.attach_to!(@entry) }
    end

    hidden = PostRemoval.change!(@entry.reload, actor: @moderator, revision: PostRemoval.revision(@entry), restore: false, reason: "Reviewed")
    restored = PostRemoval.change!(hidden, actor: @moderator, revision: PostRemoval.revision(hidden), restore: true, reason: "Reviewed")
    assert restored.edit_locked?
    @entry.reload
    get edit_staff_post_path(@entry)
    assert_response :success
    patch staff_post_path(@entry), params: { body: "Staff correction", markup: "plain",
      reason: "Correct the wording", revision: PostRemoval.revision(@entry.reload) }
    assert_response :see_other
    assert_equal "Staff correction", @entry.reload.body
    assert @entry.edit_locked?
    author.get history_post_path(@entry)
    author.assert_response :success
    author.assert_includes author.response.body, "A draft to review"

    guest = open_session
    guest.get topic_path(@topic)
    guest.assert_select ".post-edit-lock, .post-edit-lock-action", count: 0
    get edit_post_edit_lock_path(@entry)
    assert_select "input[name=locked][value='0']"
    patch post_edit_lock_path(@entry), params: { revision: PostRemoval.revision(@entry.reload), locked: "0", reason: "Reviewed" }
    assert_response :see_other
    assert_not @entry.reload.edit_locked?
    assert_equal "unlock_post_edit", ModerationEvent.order(:id).last.action
    author.get edit_post_path(@entry)
    author.assert_response :success
    author.delete post_image_path(@entry, image)
    author.assert_response :see_other
  end

  test "confirmation validates exact revision and current moderation scope" do
    sign_in(@moderator)
    token = PostRemoval.revision(@entry)
    assert_no_difference "ModerationEvent.count" do
      patch post_edit_lock_path(@entry), params: { revision: token, locked: "1", reason: " " }
      assert_response :unprocessable_content
      assert_select ".alert", /Give a reason/
      patch post_edit_lock_path(@entry), params: { revision: token, locked: "bad", reason: "Review" }
      assert_response :unprocessable_content
      travel 1.second do
        @entry.update!(body: "Changed after confirmation")
      end
      patch post_edit_lock_path(@entry), params: { revision: token, locked: "1", reason: "Review" }
      assert_response :conflict
      assert_select "input[name=revision][value=?]", PostRemoval.revision(@entry.reload)
      assert_not @entry.reload.edit_locked?
      current = PostRemoval.revision(@entry)
      @grant.destroy!
      patch post_edit_lock_path(@entry), params: { revision: current, locked: "1", reason: "Review" }
      assert_response :forbidden
      assert_raises(ForumWrite::Forbidden) { @entry.change_edit_lock!(@moderator, locked: true, revision: current, reason: "Review") }
      assert_not @entry.reload.edit_locked?
    end
    author = open_session
    author.sign_in(@author)
    author.get edit_post_edit_lock_path(@entry)
    author.assert_response :forbidden
    another = @private.start_topic(@author, "Hidden topic", "Staff only").posts.sole
    get edit_post_edit_lock_path(another)
    assert_response :not_found
  end

  test "staff peer protection and owner correction survive per-post lock" do
    peer_post = @topic.posts.create!(member: @peer, body: "A moderator contribution")
    sign_in(@moderator)
    get topic_path(@topic)
    assert_select "#post-#{peer_post.id} .post-edit-lock-action", count: 0
    patch post_edit_lock_path(peer_post), params: { revision: PostRemoval.revision(peer_post), locked: "1", reason: "Review" }
    assert_response :forbidden
    assert_not peer_post.reload.edit_locked?
    owner_post = @topic.posts.create!(member: @owner, body: "Owner message")
    delete session_path
    @owner.update!(locale: "es-ES")
    sign_in(@owner)
    get edit_post_edit_lock_path(owner_post)
    assert_select "h1", "Bloquear edición del autor"
    patch post_edit_lock_path(owner_post), params: { revision: PostRemoval.revision(owner_post), locked: "1", reason: "Revisar" }
    assert_response :see_other
    get topic_path(@topic)
    assert_select "#post-#{owner_post.id} .post-edit-lock", "Edición del autor bloqueada"
    assert_select "#post-#{owner_post.id} .post-edit-lock-action", "Desbloquear edición del autor"
    assert_select "#post-#{owner_post.id} .post-tool.edit[href=?]", edit_staff_post_path(owner_post)
    assert_select ".translation_missing", count: 0
    get moderation_log_path(event_action: "lock_post_edit")
    assert_includes response.body, "Bloquear edición del autor"
  end

  test "only visible counted posts affect member totals and automatic ranks; all posts remain readable" do
    Rank.create!(name: "Arrival", minimum_posts: 1)
    Rank.create!(name: "Regular", minimum_posts: 2)
    @entry.update!(counted: false)
    counted = @forum.start_topic(@author, "Earlier contribution", "A counted post").posts.sole
    counted.update_columns(created_at: 1.day.ago)
    private_counted = @private.start_topic(@author, "Private contribution", "Private counted post").posts.sole
    private_counted.update_columns(created_at: 2.days.ago)
    assert_equal 2, Post.visible_to(nil).where(member: @author).count
    assert_equal 1, Post.visible_to(nil).counted.where(member: @author).count
    assert_equal 3, ForumTree.new(nil).post_count
    get members_path(sort: "posts")
    assert_equal [@reader.name, @author.name], css_select(".member-name strong a").first(2).map(&:text)
    get members_path(name: @author.name, sort: "posts")
    assert_select ".member-count", "1 post"
    assert_select ".member-latest a", @topic.title
    assert_select ".rank-label", "Arrival"
    get member_path(@author)
    assert_select ".profile-main dd", text: "1"
    assert_select ".rank-label", "Arrival"
    assert_select ".member-history .row", count: 2
    get topic_path(@topic)
    assert_select "#post-#{@entry.id} .rank-label", "Arrival"
    assert_select "#post-#{@entry.id} aside div", /Posts: 1/
    assert_select "article#post-#{@entry.id}"
    assert_includes response.body, @entry.body
    get activity_topic_path(@topic, after: @topic.posts.first.id, format: :json)
    assert_equal post_path(@entry), JSON.parse(response.body)["path"]
    get print_topic_path(@topic)
    assert_select ".print-title p", /2 posts/
    assert_select "article#post-#{@entry.id}"
    assert_equal 1, PostSearch.new(nil, q: "draft to review").count

    settings = SpamSetting.current
    settings.assign_attributes(enabled: true, new_member_days: 30, new_member_posts: 3)
    assert_not settings.newcomer?(@author)
    file = PersonalArchive.new(@author).build
    Zip::File.open_buffer(StringIO.new(file.read)) do |zip|
      records = zip.read("data.jsonl").lines.map { |line| JSON.parse(line) }
      ids = records.select { |row| row["type"] == "post" }.pluck("id")
      assert_includes ids, @entry.id
      assert_includes ids, counted.id
      assert_not_includes ids, private_counted.id
    end
    file.close
    sign_in(@owner)
    get member_path(@author)
    assert_select ".rank-label", "Regular"
  ensure
    file&.close unless file&.closed?
  end

  test "per-post signature flag composes with the reader preference and leaves the profile intact" do
    @entry.update!(show_signature: false)
    other = @topic.posts.create!(member: @author, body: "Ordinary signature")
    get topic_path(@topic)
    assert_select "#post-#{@entry.id} .signature > span", ""
    assert_select "#post-#{other.id} .signature > span", @author.signature
    sign_in(@reader)
    get topic_path(@topic)
    assert_select "#post-#{@entry.id} .signature > span", ""
    assert_select "#post-#{other.id} .signature > span", @author.signature
    @reader.update!(show_signatures: false)
    get topic_path(@topic)
    assert_select "#post-#{@entry.id} .signature > span", ""
    assert_select "#post-#{other.id} .signature > span", ""
    delete session_path
    get member_path(@author)
    assert_select ".profile-signature p", @author.signature
  end

  private

  def photo
    file_fixture_upload("landscape.png", "image/png")
  end
end
