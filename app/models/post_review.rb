# Queue a snapshot outside posts, search and alerts. Approval rechecks both
# accounts and publishes the exact submission in the same transaction.
class PostReview < ApplicationRecord
  belongs_to :member
  belongs_to :reviewer, class_name: "Member", optional: true
  belongs_to :forum
  belongs_to :topic, optional: true
  has_many :draft_photos, dependent: :delete_all
  has_many :photo_headers, -> { metadata.order(:id) }, class_name: "DraftPhoto"
  encrypts :payload, :reason
  scope :pending, -> { where(decision: nil) }
  scope :queue_for, ->(actor) {
    pending.where(forum_id: ForumAccess.for(actor).ids_for(:moderate)).where.not(member_id: actor.id)
  }
  scope :mine, ->(actor) { where(member: actor, forum_id: ForumAccess.for(actor).ids_for(:read)) }
  scope :status_for, ->(actor) { where(member: actor) }

  def self.snapshot(composition)
    fields = { body: composition.body, markup: composition.markup, title: composition.subject }
    fields.merge!(composition.poll_fields.draft_attributes) if composition.poll_fields
    fields[:reply_to_id] = composition.reply_to.id if composition.reply_to
    fields[:topic_prefix_id] = composition.topic_prefix_id if composition.topic_prefix_id
    fields
  end

  def matches?(composition)
    destination = composition.destination
    expected = composition.new_topic? ? forum : topic
    destination == expected && submitted_fields == self.class.snapshot(composition)
  end

  def self.hold!(member, forum, composition, spam_signal: nil)
    fields = snapshot(composition)
    if fields[:body].blank? || (composition.new_topic? && fields[:title].blank?)
      raise PostingPolicy::Blocked, I18n.t("spam_staff.queue.incomplete")
    end
    composition.poll_fields&.validate_for_review!
    create!(member: member, forum: forum, topic: (composition.destination unless composition.new_topic?),
      submission_key: composition.key, payload: fields.to_json, spam_signal: spam_signal)
  end

  # This transient link is local to the approval workflow. A post may have
  # disappeared by the time the author withdraws or downloads the text.
  def fields = submitted_fields.except(:reply_to_id)

  def decide!(actor, decision, reason)
    with_lock do
      ForumWrite.check!(actor, forum_id, :moderate, exclusive_forum: decision == "approved")
      raise ForumWrite::Forbidden if actor.id == member_id
      raise ActiveRecord::RecordNotFound if self.decision?
      raise PostingPolicy::Blocked, I18n.t("spam_staff.queue.decision_required") unless %w[approved declined].include?(decision)
      raise PostingPolicy::Blocked, I18n.t("spam_staff.queue.reason_required") unless (1..500).cover?(reason.strip.length)
      post = publish! if decision == "approved"
      draft_photos.delete_all if decision == "declined"
      update!(decision: decision, reason: reason.strip, reviewer: actor, post_id: post&.id, payload: nil)
    end
  end

  def draft_destination(actor)
    return if decision? || member_id != actor.id
    action = topic_id ? :reply : :create_topic
    return unless ForumAccess.for(actor).allowed?(forum_id, action)
    return forum unless topic_id

    target = Topic.visible_to(actor).find_by(id: topic_id, forum_id: forum_id)
    target unless target&.locked?
  end

  # Withdrawing and deciding acquire the same lock. Keep the receipt and
  # submission key, and clear the unpublished snapshot without publishing it.
  def withdraw!(actor, keep_draft: false)
    with_lock do
      raise ActiveRecord::RecordNotFound unless actor.id == member_id && !decision?
      raise ForumWrite::Forbidden unless Member.find(actor.id).login_allowed?

      if keep_draft
        destination = draft_destination(actor) or raise Composition::Conflict
        destination.with_lock do
          if topic_id && (destination.locked? || destination.forum_id != forum_id)
            raise Composition::Conflict
          end
          # Keep the old submission key on the receipt. An empty version
          # tells the editor to refuse any competing working draft.
          input = fields.merge(submission_key: SecureRandom.uuid)
          if input[:topic_prefix_id] && !TopicPrefix.available(forum, ForumAccess.new(actor)).exists?(id: input[:topic_prefix_id])
            input.delete(:topic_prefix_id)
          end
          writing = Composition.new(actor, destination, input)
          writing.select_reply(submitted_fields[:reply_to_id]) if topic_id
          draft = writing.save!
          draft_photos.update_all(draft_id: draft.id, post_review_id: nil)
        end
      else
        draft_photos.delete_all
      end
      update!(decision: "withdrawn", payload: nil)
    end
  end

  private

  def submitted_fields = JSON.parse(payload, symbolize_names: true)

  def publish!
    row_lock = Member.with_connection { |db| db.adapter_name == "PostgreSQL" ? "FOR UPDATE NOWAIT" : true }
    author = Member.lock(row_lock).find(member_id)
    access = ForumAccess.new(author)
    action = topic_id ? :reply : :create_topic
    unless access.signed_in? && access.allowed?(forum_id, action)
      raise PostingPolicy::Blocked, I18n.t("spam_staff.queue.lost_access")
    end
    board = Forum.lock.find(forum_id)
    data = submitted_fields
    digest = PostingPolicy.check!(author, data[:body], BoardSetting.current, subject: data[:title], poll: data)
    raise PostingPolicy::Blocked, I18n.t("spam_staff.queue.slow_mode") if board.posting_wait(author).positive?
    if topic_id
      target = Topic.visible_to(author).lock(row_lock).find_by(id: topic_id, forum_id: forum_id)
      raise PostingPolicy::Blocked, I18n.t("spam_staff.queue.unavailable") if !target || target.locked?
      post = target.posts.create!(member: author, body: data[:body], markup: data[:markup]) do |reply|
        if data[:reply_to_id] && Post.reply_links?
          reply.reply_to = target.posts.find_by(id: data[:reply_to_id])
        end
      end
    else
      prefix = TopicPrefix.choice!(board, data[:topic_prefix_id], access)
      target = board.start_topic(author, data[:title].strip, data[:body], markup: data[:markup])
      TopicLabel.create!(topic: target, topic_prefix: prefix) if prefix
      PollFields.new(data).publish!(target, author)
      post = target.posts.first
    end
    if draft_photos.exists?
      raise PostingPolicy::Blocked, I18n.t("spam_staff.queue.lost_access") unless access.allowed?(forum_id, :edit)
      DraftPhoto.publish_from!(self, post)
    end
    Submission.create!(member: author, destination: topic_id ? target : board, source_forum_id: board.id,
      submission_key: submission_key, body_digest: digest, post_id: post.id)
    post
  rescue PostImage::Invalid, BoardImage::Invalid => error
    raise PostingPolicy::Blocked, error.message
  end
end
