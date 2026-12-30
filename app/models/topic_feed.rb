# The two discovery lists respect forum mutes. A member can still find
# discussions they took part in, even after muting the forum.
class TopicFeed
  VIEWS = { "unread" => "Unread topics", "recent" => "Recent topics", "mine" => "My discussions" }.freeze
  attr_reader :view

  def initialize(member, requested)
    @member = member
    @view = member ? requested.presence_in(VIEWS.keys) || "unread" : "recent"
  end

  def self.label(view) = I18n.t("ui.feed_#{view}", default: VIEWS.fetch(view))

  def title = @member ? self.class.label(view) : I18n.t("navigation.posts")
  def filters = @member && view != "unread" ? { view: view } : {}

  def topics
    visible = Topic.visible_to(@member)
    return visible.recent unless @member

    case view
    when "mine"
      visible.where(id: @member.posts.select(:topic_id)).recent
    when "recent"
      ForumMute.excluding_muted(visible, @member).recent
    when "unread"
      unread = ForumMute.excluding_muted(Topic.unread_by(@member), @member)
      Topic.where(id: unread.select(:id)).recent
    end
  end

  def empty_message
    case view
    when "mine" then I18n.t("ui.feed_mine_empty")
    when "unread" then I18n.t("reading_discovery.unread_empty")
    else I18n.t("ui.no_topics")
    end
  end
end
