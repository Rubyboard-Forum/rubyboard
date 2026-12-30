class TopicTransfer
  class Invalid < StandardError; end

  def initialize(actor, source, fields)
    @actor, @source, @fields = actor, source, fields
    @reason = fields[:reason].to_s.strip
  end

  def apply!
    @source.with_lock do
      @access = ForumWrite.check!(@actor, @source.forum_id, :moderate)
      validate_topic!(@source)
      reject!(I18n.t("moderation_forms.transfer_reason")) unless (1..400).cover?(@reason.length)
      reject!(I18n.t("moderation_forms.transfer_changed")) unless @fields[:revision] == self.class.revision(@source)

      case @fields[:operation]
      when "move" then move!
      when "split" then split!
      when "merge" then merge!
      else reject!(I18n.t("moderation_forms.transfer_action"))
      end
    end
  end

  def self.revision(topic)
    Digest::SHA256.hexdigest([topic.id, topic.forum_id, topic.title, topic.pin_scope, topic.locked?,
      topic.updated_at.to_f, topic.posts.maximum(:id), topic.posts.count].to_json)
  end

  private

  def reject!(message)
    raise Invalid, message
  end

  def validate_topic!(topic)
    raise ForumWrite::Forbidden if topic.board_pin? && !@access.owner?
    reject!(I18n.t("moderation_forms.transfer_hidden")) if Post.removed.exists?(topic_id: topic.id)
    reject!(I18n.t("moderation_forms.transfer_review")) if PostReview.pending.exists?(topic_id: topic.id)
    raise ActiveRecord::RecordNotFound unless topic.posts.exists?
  end

  def record!(action, related, detail)
    ModerationEvent.record!(actor: @actor, action: action, target: @source, forum: @source.forum,
      related_forum: related, reason: "#{detail} · #{@reason}")
  end

  def move!
    destination = Forum.where(id: @access.ids_for(:moderate)).find(@fields[:forum_id])
    @access = ForumWrite.check!(@actor, destination.id, :moderate)
    reject!(I18n.t("moderation_forms.transfer_forum")) if destination.id == @source.forum_id
    # A local moderator cannot widen the audience of a private discussion.
    unless @access.owner? || policy_root(@source.forum) == policy_root(destination)
      reject!(I18n.t("moderation_forms.transfer_owner"))
    end
    reject!(I18n.t("moderation_forms.transfer_audience")) unless @fields[:confirm] == "1"
    record!(:move_topic, destination, "Forum ##{@source.forum_id} → ##{destination.id}")
    @source.update!(forum: destination)
    @source
  end

  def policy_root(forum)
    forum.trail.reverse.find { |branch| branch.access_mode != "inherit" }&.id
  end

  def split!
    first = @source.posts.find(@fields[:post_id])
    reject!(I18n.t("moderation_forms.transfer_first")) if first.id == @source.posts.first.id
    destination = @source.forum.topics.create!(title: @fields[:title].to_s.strip, locked: @source.locked?)
    previous = @source.posts.where("id < ?", first.id).maximum(:id)
    marks = ReadMark.where(topic_id: @source.id, post_id: first.id..)
    marks.in_batches do |batch|
      rows = batch.pluck(:member_id, :post_id).map do |member_id, post_id|
        { member_id: member_id, post_id: post_id, topic_id: destination.id }
      end
      ReadMark.insert_all!(rows) if rows.any?
      batch.update_all(post_id: previous)
    end
    move_posts!(@source.posts.where(id: first.id..), destination)
    # Detach crossing branches in either direction, including imported posts
    # whose parent may have a later local ID. Preserve both internal trees.
    if Post.reply_links?
      Post.where(topic: @source, reply_to_id: destination.posts.select(:id)).update_all(reply_to_id: nil)
      Post.where(topic: destination, reply_to_id: @source.posts.select(:id)).update_all(reply_to_id: nil)
    end
    @source.touch
    record!(:split_topic, destination.forum, "From post ##{first.id} to topic ##{destination.id}")
    destination
  end

  def merge!
    target_id = @fields[:destination_id].to_s
    reject!(I18n.t("moderation_forms.transfer_destination")) unless target_id.match?(/\A[1-9]\d{0,17}\z/)
    destination = Topic.where(forum_id: @source.forum_id).where.not(id: @source.id).lock.find(target_id)
    validate_topic!(destination)
    reject!(I18n.t("moderation_forms.transfer_poll")) if Poll.exists?(topic_id: @source.id)
    reject!(I18n.t("moderation_forms.transfer_locked")) if @source.locked? && !destination.locked?
    reject!(I18n.t("moderation_forms.transfer_confirm")) unless @fields[:confirm] == "1"
    drafts = Draft.where(destination: @source)
    if drafts.working.where(member_id: Draft.working.where(destination: destination).select(:member_id)).exists?
      reject!(I18n.t("moderation_forms.transfer_draft"))
    end
    combined_views = @source.view_count + destination.view_count
    reject!(I18n.t("moderation_forms.transfer_views")) if combined_views > Topic::MAX_VIEWS
    destination.update_column(:view_count, combined_views)
    record!(:merge_topic, destination.forum, "Into topic ##{destination.id}")
    merge_progress!(destination)
    merge_follows!(destination)
    drafts.update_all(destination_id: destination.id)
    move_posts!(@source.posts, destination)
    PostRedirect.where(topic: @source).update_all(topic_id: destination.id)
    TopicRedirect.where(topic: @source).update_all(topic_id: destination.id)
    TopicRedirect.create!(old_id: @source.id, topic: destination)
    @source.destroy!
    destination.touch
    destination
  end

  def move_posts!(scope, destination)
    Submission.where(destination: @source, post_id: scope.reorder(nil).select(:id)).update_all(destination_id: destination.id)
    scope.reorder(nil).update_all(topic_id: destination.id)
  end

  def merge_follows!(destination)
    TopicFollow.where(topic: @source).find_in_batches do |batch|
      rows = batch.map { |follow| { member_id: follow.member_id, topic_id: destination.id, kind: follow.kind } }
      TopicFollow.insert_all(rows, unique_by: %i[member_id kind topic_id])
    end
    TopicFollow.where(topic: @source).delete_all
  end

  # A single cursor can only represent a contiguous prefix. Stop at the
  # first unread post from either thread, even if later posts were read.
  def merge_progress!(destination)
    left, right = [@source, destination].map { |topic| topic.posts.pluck(:id) }
    marks = ReadMark.where(topic_id: [@source.id, destination.id])
    positions = marks.pluck(:member_id, :topic_id, :post_id).group_by(&:first)
    marks.delete_all
    positions.each_slice(250) do |batch|
      rows = batch.filter_map do |member_id, entries|
        cursor = entries.to_h { |_, topic_id, post_id| [topic_id, post_id] }
        gap = [left.bsearch { |id| id > cursor.fetch(@source.id, 0) },
               right.bsearch { |id| id > cursor.fetch(destination.id, 0) }].compact.min
        last = [left, right].filter_map do |ids|
          stop = gap && ids.bsearch_index { |id| id >= gap }
          stop == 0 ? nil : ids[(stop || ids.size) - 1]
        end.max
        { member_id: member_id, topic_id: destination.id, post_id: last } if last
      end
      ReadMark.insert_all!(rows) if rows.any?
    end
  end
end
