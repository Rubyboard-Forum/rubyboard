# A staff member can split a few replies into a new topic, or hide them.
# Neither operation changes forums. Moving to a different audience needs
# its own permission check and confirmation in TopicTransfer.
class ReplySelection
  class Invalid < StandardError; end
  LIMIT = 50
  attr_reader :ids, :posts, :operation, :title, :reason, :groups, :photos, :files, :held, :confirmation

  def initialize(actor, topic, fields)
    @actor, @topic = actor, topic
    @operation = fields[:operation].to_s
    @title = fields[:title].to_s.strip
    @reason = fields[:reason].to_s.strip
    raw = fields.fetch(:posts, [])
    valid = raw.is_a?(Array) && raw.size <= LIMIT && raw.all? { |id| /\A[1-9]\d{0,17}\z/.match?(id.to_s) }
    reject!(:limit) unless valid
    @ids = raw.map(&:to_i).uniq.sort
  end

  def split? = operation == "split"
  def guest_access? = @guest_access

  # Only repair the picker. A confirmation always needs its exact set of posts.
  def drop_unavailable!
    return false if ids.empty?

    available = @topic.posts.where(id: ids).ids - [@topic.posts.pick(:id)]
    return false if available == ids

    @ids = available
    true
  end

  def review!(writing: false)
    reject!(:blank) if ids.empty?
    reject!(:invalid) unless %w[split hide].include?(operation)
    reject!(:title) if split? && !(1..120).cover?(title.length)
    reject!(:reason) unless (1..400).cover?(reason.length)

    rows = @topic.posts.where(id: ids).numbered.preload(:member)
    @posts = rows.lock(writing).to_a
    reject!(:changed) unless posts.map(&:id) == ids
    reject!(:first) if posts.first.reply_number.to_i == 1

    @posts.each { |post| post.topic = @topic }
    @revision = TopicTransfer.revision(@topic)
    audience = readers
    media = attachments
    @snapshot = Digest::SHA256.hexdigest([operation, title, reason, @revision, audience, media,
      posts.map { |post| PostRemoval.revision(post) }].to_json)
    @confirmation = verifier.generate(@snapshot, purpose: purpose, expires_in: 15.minutes) unless writing
    self
  end

  def apply!(token)
    @topic.with_lock do
      access = ForumWrite.check!(@actor, @topic.forum_id, :moderate)
      raise ForumWrite::Forbidden if @topic.board_pin? && !access.owner?

      review!(writing: true)
      reject!(:changed) unless token.is_a?(String) && token.bytesize <= 4096 &&
        verifier.verified(token, purpose: purpose) == @snapshot

      if split?
        fields = { operation: "split", revision: @revision, title: title, reason: reason }
        TopicTransfer.new(@actor, @topic, fields).apply!(selected_ids: ids)
      else
        posts.each do |post|
          PostRemoval.change!(post, actor: @actor, reason: reason, revision: PostRemoval.revision(post), restore: false)
        end
        @topic
      end
    end
  end

  private

  def verifier = Rails.application.message_verifier("selected-replies")
  def purpose = "moderator:#{@actor.id}:topic:#{@topic.id}"

  def reject!(key)
    raise Invalid, I18n.t("reply_selection.#{key}", limit: LIMIT)
  end

  def readers
    @guest_access = ForumAccess.new(nil).allowed?(@topic.forum_id, :read)
    # A member must clear each restricted parent. Groups on one row are
    # alternatives. Owners always retain access, even to a staff-only row.
    trail = @topic.forum.trail
    grants = ForumGrant.where(forum_id: trail).preload(:group).order(:id).group_by(&:forum_id)
    @groups = trail.filter_map do |forum|
      next if forum.access_mode == "inherit"
      next [] if forum.access_mode == "staff"

      local = grants.fetch(forum.id, [])
      members = local.find { |grant| grant.audience == "members" }
      next if forum.access_mode != "groups" && (!members || members.can_read?)
      local.filter_map { |grant| grant.group&.name if grant.can_read? }
    end
    [@guest_access, @groups, trail.map { |f| [f.id, f.name, f.access_mode] },
      grants.values.flatten.map { |g| [g.forum_id, g.audience, g.group_id, g.can_read?] }]
  end

  def attachments
    images = PostImage.where(post_id: ids).order(:id).pluck(:id, :updated_at)
    documents = PostAttachment.where(post_id: ids).order(:id).pluck(:id, :lock_version, :released_at)
    @photos = images.size
    @held = documents.count { |_, _, released| released.nil? }
    @files = documents.size - @held
    [images, documents]
  end
end
