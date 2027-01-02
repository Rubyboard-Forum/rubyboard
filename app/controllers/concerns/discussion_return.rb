# Only carry numeric discussion identifiers through session rotation. A
# submitted URL is never used for a redirect, even on our own host.
module DiscussionReturn
  extend ActiveSupport::Concern

  private

  def discussion_target
    keys = %i[back_topic back_post back_page back_reply]
    fields = params.slice(*keys).permit(*keys).to_h
    fields.select { |_, n| n.is_a?(String) && n.match?(/\A[1-9]\d{0,17}\z/) }
  end

  def after_sign_in_path(member, target)
    return root_path unless target&.key?("back_topic")

    topic = Topic.visible_to(member).find_by(id: target["back_topic"])
    return root_path unless topic

    if target["back_post"]
      post = topic.posts.numbered.find_by(id: target["back_post"])
      unless post
        flash[:notice] = I18n.t("member_forms.post_removed")
        return topic_path(topic)
      end
    end
    page = target["back_page"]&.to_i
    if target["back_reply"] == "1"
      if topic.locked? || !ForumAccess.for(member).allowed?(topic.forum_id, :reply)
        flash[:notice] = I18n.t(topic.locked? ? "ui.topic_locked" : "discussion.no_reply")
      else
        page = (post.reply_number.to_i - 1) / board_config.posts_per_page + 1 if post
        return topic_path(topic, page: page, reply_to_id: post&.id, anchor: "reply")
      end
    end
    post ? helpers.post_link(post) : topic_path(topic, page: page)
  end
end
