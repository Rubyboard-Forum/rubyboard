class StaffEditsController < ApplicationController
  before_action :require_member
  before_action :load_post

  def edit
    @body = @post.body
    @markup = @post.markup
  end

  def update
    @body = params[:body].is_a?(String) ? params[:body].gsub(/\r\n?/, "\n") : ""
    @markup = params[:markup].to_s
    @reason = params[:reason] if params[:reason].is_a?(String)
    return head :unprocessable_content unless PostMarkup::FORMATS.key?(@markup) && @body.length <= 10_000

    if params[:intent] == "preview"
      @preview = true
      raise PostEditing::RevisionConflict unless params[:revision] == PostRemoval.revision(@post)
      return render :edit
    end

    saved = @post.staff_revise!(current_member, @body, markup: @markup, reason: @reason, revision: params[:revision])
    redirect_to helpers.post_link(@post), status: :see_other, notice: saved ? t("moderation_forms.staff_saved") : t("moderation_forms.post_unchanged")
  rescue PostEditing::RevisionConflict
    @conflict = true
    render_error(t("moderation_forms.edit_changed"), :conflict)
  rescue ActiveRecord::RecordInvalid => error
    render_error(error.record.errors.full_messages.to_sentence, :unprocessable_content)
  rescue PostingPolicy::Blocked => error
    render_error(error.message, :unprocessable_content)
  end

  private

  def load_post
    @post = Post.visible_to(current_member).find(params[:id])
    raise ForumWrite::Forbidden unless @post.staff_editable_by?(current_member)
    @forum = @post.topic.forum
    @photos = PostImage.for_page([@post]).fetch(@post.id, [])
    PostingPolicy.check_open!
  end

  def render_error(message, status)
    ForumAccess.invalidate!
    Post.uncached { load_post }
    @conflict ||= params[:revision] != PostRemoval.revision(@post)
    flash.now[:alert] = message
    render :edit, status: status
  end
end
