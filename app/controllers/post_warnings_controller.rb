class PostWarningsController < ApplicationController
  before_action :require_member
  before_action :load_post
  rate_limit to: 10, within: 10.minutes, only: :create, by: -> { current_member.id }

  def new
    @warned = PostWarning.warned?(@post)
    @category = "other"
  end

  def create
    @category = params[:category].is_a?(String) ? params[:category] : "other"
    @reason = params[:reason].gsub(/\r\n?/, "\n").strip if params[:reason].is_a?(String)
    PostWarning.issue!(@post, actor: current_member, category: @category, reason: @reason, revision: params[:revision])
    redirect_to post_path(@post), status: :see_other, notice: t("moderation_forms.warning_issued")
  rescue PostWarning::Conflict => error
    redirect_to post_path(@post), status: :see_other, alert: error.message
  rescue ActiveRecord::RecordInvalid => error
    flash.now[:alert] = error.record.errors.full_messages.to_sentence
    render :new, status: :unprocessable_content
  end

  private

  def load_post
    @post = Post.visible_to(current_member).find(params[:post_id])
    @forum = @post.topic.forum
    PostWarning.authorize!(current_member, @post)
  end
end
