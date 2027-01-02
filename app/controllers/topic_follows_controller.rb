class TopicFollowsController < ApplicationController
  before_action :require_member
  around_action :with_readable_topic, except: :index

  def index
    @bookmarks = kind == "bookmark"
    unless @bookmarks
      @watched_forums = ForumWatch.forums_for(current_member).order(:name)
      muted_ids = ForumMute.where(member: current_member).select(:forum_id)
      @muted_forums = Forum.visible_to(current_member).where(id: muted_ids).order(:name)
    end
    topics = TopicFollow.topics_for(current_member, kind).recent
    @list = TopicList.new(topics, current_member, params[:page], per_page: board_config.topics_per_page)
    if @bookmarks
      ids = @list.rows.map { |row| row.topic.id }
      @bookmark_places = TopicFollow.joins("INNER JOIN posts ON posts.id = topic_follows.bookmark_post_id AND posts.topic_id = topic_follows.topic_id")
        .where(member: current_member, kind: kind, topic_id: ids, posts: { removed_at: nil })
        .pluck(:topic_id, :bookmark_post_id).to_h
    end
  end

  def update
    follow = TopicFollow.find_or_initialize_by(member: current_member, topic: @topic, kind: kind)
    if kind == "bookmark"
      page = Pagination.new(@topic.posts.count, per_page: board_config.posts_per_page, requested: params[:page])
      follow.bookmark_post_id = @topic.posts.offset(page.offset).first&.id if page.page > 1
    end
    follow.save!
    if kind == "bookmark"
      finish("Topic bookmarked.")
    elsif ForumMute.exists?(member: current_member, forum_id: @topic.forum_id)
      finish("Subscribed. Unmute the forum to receive reply alerts.")
    else
      finish("Subscribed. New replies will appear in Alerts.")
    end
  end

  def destroy
    TopicFollow.where(member: current_member, topic: @topic, kind: kind).delete_all
    finish(kind == "bookmark" ? "Bookmark removed." : "Unsubscribed from this topic.")
  end

  private

  def with_readable_topic
    Topic.transaction do
      @topic = Topic.visible_to(current_member).lock.find(params[:topic_id])
      ForumWrite.check!(current_member, @topic.forum_id, :read)
      yield
    end
  end

  def kind
    request.path_parameters.fetch(:kind)
  end

  def finish(message)
    redirect_to topic_path(@topic, page: [params[:page].to_s.to_i, 1].max),
      status: :see_other, notice: message
  end
end
