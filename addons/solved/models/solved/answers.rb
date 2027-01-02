module Solved
  class Answers
    class Changed < StandardError; end
    Discussion = Data.define(:answer_id, :number, :can_choose)

    def initialize(plugin)
      @plugin = plugin
    end

    def forums
      @plugin.addon_links.where(name: "questions", topic_id: nil)
    end

    def enabled?(forum)
      forums.exists?(forum_id: forum.id)
    end

    def configure!(forum, owner, enabled)
      Forum.transaction do
        authorize!(owner)
        access = ForumWrite.check!(owner, forum.id, :moderate, exclusive_forum: true)
        raise ForumWrite::Forbidden unless access.owner?

        setting = forums.find_or_initialize_by(forum: forum)
        if enabled
          setting.save! if setting.new_record?
        elsif setting.persisted?
          setting.destroy!
        end
      end
    end

    def visible(member)
      # A reference never grants access. Check the original forum, the live
      # topic and the current post together before offering a permalink.
      answers.joins(:topic, :post)
        .where(forum_id: forums.select(:forum_id), post_id: Post.visible_to(member).select(:id))
        .where("addon_links.forum_id = topics.forum_id AND posts.topic_id = topics.id")
        .where("EXISTS (SELECT 1 FROM posts earlier WHERE earlier.topic_id = topics.id AND earlier.removed_at IS NULL AND earlier.id < posts.id)")
    end

    def filter(forum, member, value)
      return unless enabled?(forum)
      answered = visible(member).select(:topic_id)
      topics = forum.topics
      value == "answered" ? topics.where(id: answered) : topics.where.not(id: answered)
    end

    def discussion(topic, member)
      return unless enabled?(topic.forum)
      answer = visible(member).find_by(topic: topic)
      number = topic.posts.where(id: ..answer.post_id).count if answer
      allowed = member && can_choose?(topic, member, ForumAccess.for(member))
      Discussion.new(answer&.post_id, number, allowed)
    end

    def change!(topic, actor, previous:, post_id:)
      topic.with_lock do
        authorize!(actor)
        access = ForumWrite.check!(actor, topic.forum_id, :read)
        raise ActiveRecord::RecordNotFound unless enabled?(topic.forum)
        raise ForumWrite::Forbidden if BoardSetting.current.read_only? || !can_choose?(topic, actor, access)

        current = visible(actor).find_by(topic: topic)
        raise Changed unless previous == current&.post_id.to_s
        if post_id
          raise ActiveRecord::RecordNotFound unless /\A[1-9]\d{0,17}\z/.match?(post_id)
          reply = topic.posts.lock.find(post_id)
          raise ForumWrite::Forbidden if reply.id == topic.posts.first.id
          link = answers.find_or_initialize_by(topic: topic)
          link.update!(forum: topic.forum, post: reply)
        else
          raise Changed unless current
          current.destroy!
        end
      end
    end

    private

    def authorize!(member)
      @plugin.lock!("FOR SHARE")
      raise ActiveRecord::RecordNotFound unless @plugin.active? && @plugin.visible_to?(member)
    end

    def answers = @plugin.addon_links.where(name: "answer")

    def can_choose?(topic, member, access)
      return access.owner? if topic.board_pin?
      return true if access.moderator?(topic.forum)
      return false if topic.locked? || !access.allowed?(topic.forum, :reply)

      # Hiding the first post must never turn the next author into the asker.
      original = Post.with_removed.where(topic: topic).order(:id).pick(:member_id)
      original == member.id
    end
  end
end
