class SavedPostsController < ApplicationController
  before_action :require_member

  def index
    scope = SavedPost.available_to(current_member)
    set_pagination(scope.count, per_page: 20)
    ids = scope.order(id: :desc).limit(20).offset(@offset).pluck(:post_id)
    @posts = Post.visible_to(current_member).where(id: ids).in_order_of(:id, ids)
      .preload(:member, topic: :forum)
  end

  def update
    with_post { |post| SavedPost.find_or_create_by!(member: current_member, post: post) }
  end

  def destroy
    with_post { |post| SavedPost.where(member: current_member, post: post).delete_all }
  end

  private

  def with_post
    post = Post.visible_to(current_member).find(params[:id])
    post.topic.with_lock do
      ForumWrite.check!(current_member, post.topic.forum_id, :read)
      post = post.topic.posts.find(post.id)
      yield post
    end
    saved = action_name == "update"
    notice = t(saved ? "discussion.saved_note" : "discussion.unsaved_note")
    if request.format.json?
      render json: { saved: saved, notice: notice }
    elsif params[:list] == "1"
      redirect_to saved_posts_path(page: params[:page].to_i.clamp(1, 1_000_000)), notice: notice, status: :see_other
    else
      redirect_to helpers.post_link(post), notice: notice, status: :see_other
    end
  end
end
