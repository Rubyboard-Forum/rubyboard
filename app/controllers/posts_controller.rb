class PostsController < ApplicationController
  include Composing
  before_action :require_member, only: :create

  def show
    if (post = Post.visible_to(current_member).find_by(id: params[:id]))
      show_post = post.id if params[:show_post] == post.id.to_s
      redirect_to helpers.post_link(post, show_post: show_post), status: :found
    else
      destination = Topic.visible_to(current_member).find(PostRedirect.find(params[:id]).topic_id)
      redirect_to topic_path(destination), notice: t("member_forms.post_removed"), status: :found
    end
  end

  def create
    @topic = Topic.visible_to(current_member).find(params[:topic_id])
    @forum = @topic.forum
    compose(@topic)
  end
end
