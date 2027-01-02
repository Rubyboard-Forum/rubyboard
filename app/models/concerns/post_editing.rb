module PostEditing
  extend ActiveSupport::Concern

  class NotAllowed < StandardError; end
  class RevisionConflict < StandardError; end

  included do
    has_many :revisions, class_name: "PostRevision", dependent: :delete_all
    has_many :archived_revisions, -> { where(kind: "revision") }, class_name: "ImportedHistory", dependent: :delete_all
    has_many :historical_edits, class_name: "HistoricalPostEdit", dependent: :delete_all
  end

  class_methods do
    def staff_edited_ids(posts)
      ids = posts.select { |post| post.revision_number.positive? }.map(&:id)
      ModerationEvent.where(action: "edit_post", target_type: "Post", target_id: ids).distinct.pluck(:target_id).to_set
    end
  end

  def staff_editable_by?(actor, access: ForumAccess.for(actor))
    return false unless actor && !removed? && access.moderator?(topic.forum_id)
    # An owner may correct their own old or locked posts without gaining
    # permission to warn or restrict their own account.
    return true if access.owner?
    return false if topic.board_pin?

    access.can_moderate_member?(member, topic.forum)
  end

  def edit_deadline
    created_at + Integer(ENV.fetch("RUBYBOARD_EDIT_MINUTES", "60"), 10).minutes
  end

  def removal_deadline
    created_at + Integer(ENV.fetch("RUBYBOARD_REMOVE_MINUTES", "15"), 10).minutes
  end

  def editable_by?(author)
    author_can_change?(author) && Time.current < edit_deadline
  end

  def has_edit_history? = last_edited_at.present? || revision_number.positive?

  def removable_by?(author, has_other_posts: nil)
    return false unless author_can_change?(author) && Time.current < removal_deadline
    return has_other_posts unless has_other_posts.nil?

    other_posts?
  end

  def other_posts?
    topic.posts.where.not(id: id).exists?
  end

  def revise!(author, text, revision:, markup: self.markup)
    with_locked_post do
      ForumWrite.check!(author, topic.forum_id, :edit)
      raise NotAllowed unless editable_by?(author)
      check_revision!(revision)
      next if text == body && markup == self.markup

      SpamProtection.check_edit!(author, body, text, forum_post: true)
      save_revision!(text, markup, editor: author)
    end
  rescue SpamProtection::Blocked => error
    SpamActivity.record!("post_edit", error.signal)
    raise
  end

  # PostImage holds the post and member locks. This operation only strips a
  # deleted photo's placement. It accepts no replacement text from the form.
  def remove_photo_placement!(image, author)
    unless image.destroyed? && image.post_id == id && image.member_id == author.id && editable_by?(author)
      raise NotAllowed
    end

    text = DraftPhoto.rewrite(body, markup, image.id => nil)
    return if text == body

    save_revision!(text.presence || I18n.t("photos.removed"), markup, editor: author, context: :photo_removal)
  end

  def staff_revise!(actor, text, revision:, markup:, reason:)
    self.class.uncached do
      with_locked_post do
        access = ForumWrite.check!(actor, topic.forum_id, :moderate)
        raise ForumWrite::Forbidden unless staff_editable_by?(actor, access: access)
        raise RevisionConflict unless revision == PostRemoval.revision(self)
        next false if text == body && markup == self.markup

        ModerationEvent.record!(actor: actor, target: self, forum: topic.forum, action: :edit_post, reason: reason)
        save_revision!(text, markup, editor: actor)
      end
    end
  end

  # This is a per-post author restriction. Staff with ordinary edit
  # authority can still correct the post or change the edit lock.
  def change_edit_lock!(actor, locked:, revision:, reason:)
    raise ArgumentError unless [true, false].include?(locked)

    self.class.uncached do
      with_locked_post do
        access = ForumWrite.check!(actor, topic.forum_id, :moderate)
        raise ForumWrite::Forbidden unless staff_editable_by?(actor, access: access)
        raise RevisionConflict unless revision == PostRemoval.revision(self)
        next false if edit_locked? == locked

        ModerationEvent.record!(actor: actor, target: self, forum: topic.forum,
          action: locked ? :lock_post_edit : :unlock_post_edit, reason: reason)
        update!(edit_locked: locked)
        true
      end
    end
  end

  def remove_by!(author, revision:)
    with_locked_post do
      ForumWrite.check!(author, topic.forum_id, :edit)
      raise NotAllowed unless removable_by?(author)
      check_revision!(revision)
      PostingPolicy.check_open!
      destroy!
    end
  end

  private

  def save_revision!(text, format, editor:, context: :update)
    PostingPolicy.check_links!(text) unless context == :photo_removal
    previous = { body: body, markup: markup }
    edited_at = Time.current
    assign_attributes(body: text, markup: format, revision_number: revision_number + 1,
      last_edited_at: [last_edited_at, edited_at].compact.max)
    save!(context: context)
    revisions.create!(previous.merge(editor: editor, created_at: edited_at))
  end

  def author_can_change?(author)
    author.present? && author.id == member_id && !edit_locked? && !topic.locked? &&
      ForumAccess.for(author).allowed?(topic.forum_id, :edit)
  end

  def check_revision!(revision)
    raise RevisionConflict unless revision.to_s == revision_number.to_s
  end

  # Use the same lock order as replies. Another tab may have locked the
  # topic or removed the only other post since the confirmation page opened.
  def with_locked_post
    conversation = topic
    conversation.with_lock do
      lock!
      raise ActiveRecord::RecordNotFound unless topic_id == conversation.id && !removed?
      self.topic = conversation
      yield
    end
  end
end
