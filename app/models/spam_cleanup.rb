# Bind the selection to the posts actually viewed: member, content, topic
# and forum, including the files published when the moderator reviewed it.
# Every write also passes through the ordinary removal service.
class SpamCleanup
  MAX = 25
  class Changed < StandardError; end

  attr_reader :posts, :published_attachments

  def self.scope_for(actor, member, access: ForumAccess.for(actor))
    forums = Forum.where(id: access.ids_for(:moderate)).select { |forum| access.can_moderate_member?(member, forum) }
    scope = Post.where(member: member).joins(:topic).where(topics: { forum_id: forums.map(&:id) })
    access.owner? ? scope : scope.where(topics: { board_pin: false })
  end

  def self.published_attachments(actor, posts)
    PostAttachment.readable_by(actor).where(post_id: posts.map(&:id)).order(:id)
      .pluck(:post_id, :id, :lock_version).group_by(&:first)
  end

  def self.list_token(actor, posts, attachments: published_attachments(actor, posts))
    entries = posts.to_h { |post| [post.id.to_s, revision(post, attachments.fetch(post.id, []))] }
    sign(actor, "list", entries)
  end

  def self.select(actor, ids, token)
    entries = verify(actor, "list", token)
    raise Changed unless ids.is_a?(Array) && (1..MAX).cover?(ids.length)
    raise Changed unless ids.uniq.size == ids.size && ids.all? { |id| entries.key?(id) }

    new(actor, entries.slice(*ids))
  end

  def self.commit!(actor, token, reason)
    entries = verify(actor, "selection", token)
    Post.uncached do
      SpamCleanupBatch.transaction(requires_new: true) do
        access = ForumAccess.new(actor)
        selection = new(actor, entries, access: access)
        receipt = SpamCleanupBatch.create!(actor: actor, member: selection.posts.first.member)
        selection.posts.each do |post|
          hidden = PostRemoval.change!(post, actor: actor, reason: reason,
            revision: PostRemoval.revision(post), restore: false)
          receipt.items.create!(moderation_event: hidden.removal_event)
        end
        receipt
      end
    end
  rescue ActiveRecord::RecordNotFound, ForumWrite::Forbidden
    raise Changed
  end

  def initialize(actor, entries, access: ForumAccess.for(actor))
    @actor = actor
    @entries = entries
    @posts = Post.joins(:topic).where(id: entries.keys, topics: { forum_id: access.ids_for(:moderate) })
      .preload(:member, topic: :forum).order(:id).to_a
    raise Changed unless @posts.size == entries.size && @posts.map(&:member_id).uniq.one?

    @posts.each do |post|
      raise Changed unless (access.owner? || !post.topic.board_pin?) &&
        access.can_moderate_member?(post.member, post.topic.forum)
    end

    @published_attachments = self.class.published_attachments(actor, @posts)
    @posts.each do |post|
      raise Changed unless entries.fetch(post.id.to_s) == self.class.revision(post, @published_attachments.fetch(post.id, []))
    end
  end

  def token = self.class.sign(@actor, "selection", @entries)

  def self.revision(post, attachments)
    Digest::SHA256.hexdigest([PostRemoval.revision(post), post.member_id, post.topic.title,
      post.topic.board_pin?, post.topic.forum.name, attachments].to_json)
  end

  def self.sign(actor, purpose, entries)
    verifier.generate(entries, purpose: "#{purpose}:#{actor.id}", expires_in: 15.minutes)
  end

  def self.verify(actor, purpose, token)
    raise Changed unless token.is_a?(String) && token.bytesize <= 12_000
    entries = verifier.verified(token, purpose: "#{purpose}:#{actor.id}")
    raise Changed unless entries.is_a?(Hash) && (1..MAX).cover?(entries.size)

    entries
  end

  def self.verifier = Rails.application.message_verifier("spam-cleanup")
end
