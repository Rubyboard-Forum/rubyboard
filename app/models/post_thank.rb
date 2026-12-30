class PostThank < ApplicationRecord
  belongs_to :post
  belongs_to :member
  validate :valid_participant

  # Call only with a page of readable published posts. Fetch the counts and
  # the reader's own selections without loading the identities of others.
  def self.for_page(posts, viewer)
    scope = where(post_id: posts.map(&:id))
    [scope.group(:post_id).count, viewer ? scope.where(member: viewer).pluck(:post_id).to_set : Set.new]
  end

  # The interactive path checks current access and state under the same
  # topic/post/member lock order as photo editing. A private import can
  # retain eligible historical thanks by creating rows directly.
  def self.change!(actor, post_id, adding:)
    raise ArgumentError unless [true, false].include?(adding)

    uncached do
      transaction do
        initial = Post.find(post_id)
        topic = Topic.lock.find(initial.topic_id)
        post = Post.lock.where(topic_id: topic.id).find(initial.id)
        post.topic = topic
        member = Member.lock.find(actor.id)
        ForumWrite.check!(member, topic.forum_id, adding ? :reply : :read)
        settings = BoardSetting.lock.find_by(id: 1)
        raise ForumWrite::Forbidden unless settings&.post_thanks_enabled? && member.id != post.member_id
        PostingPolicy.check_open!(settings)
        if adding
          raise ForumWrite::Forbidden if member.needs_first_post_review?(settings)
          find_or_create_by!(member: member, post: post)
        else
          where(member: member, post: post).delete_all
        end
        post
      end
    end
  end

  private

  def valid_participant
    if member_id == post&.member_id || post&.removed? || member&.closed? ||
        ArchiveIdentity.exists?(member_id: member_id, status: "guest")
      errors.add(:member, :invalid)
    end
  end
end
