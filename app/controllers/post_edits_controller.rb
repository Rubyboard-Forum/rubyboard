class PostEditsController < ApplicationController
  before_action :require_member
  before_action :load_post

  rescue_from PostEditing::NotAllowed do
    render plain: t(@post&.edit_locked? ? "post_flags.author_locked" : "post_flags.author_cannot_change"), status: :forbidden
  end

  def edit
    raise PostEditing::NotAllowed unless @post.editable_by?(current_member)
    @body = @post.body
    @markup = @post.markup
  end

  def update
    @body = params[:body].is_a?(String) ? params[:body].gsub(/\r\n?/, "\n") : ""
    @markup = params.fetch(:markup, @post.markup).to_s
    if params[:intent] == "preview"
      raise PostEditing::NotAllowed unless @post.editable_by?(current_member)
      return head :unprocessable_content unless PostMarkup::FORMATS.key?(@markup) && @body.length <= 10_000
      @preview = true
      @conflict = params[:revision_number].to_s != @post.revision_number.to_s
      return render :edit
    end
    @post.revise!(current_member, @body, revision: params[:revision_number], markup: @markup)
    redirect_to helpers.post_link(@post), notice: "Post saved.", status: :see_other
  rescue PostEditing::RevisionConflict
    @conflict = true
    flash.now[:alert] = "This post changed while you were editing. Compare the saved version with your draft before saving again."
    render :edit, status: :conflict
  rescue SpamProtection::Blocked => error
    flash.now[:alert] = error.message
    @post.reload
    render :edit, status: :unprocessable_content
  rescue ActiveRecord::RecordInvalid => error
    flash.now[:alert] = error.record.errors.full_messages.to_sentence
    @post.reload
    render :edit, status: :unprocessable_content
  end

  def history
    @imported_versions = ImportedHistory.versions_for(@post, current_member)
    @revisions = @post.revisions.includes(:editor).order(id: :desc)
    @historical_edits = @post.historical_edits.includes(:editor).order(edited_at: :desc, id: :desc)
  end

  def remove
    raise PostEditing::NotAllowed unless @post.removable_by?(current_member)
  end

  def destroy
    @post.remove_by!(current_member, revision: params[:revision_number])
    redirect_to topic_path(@post.topic_id), notice: "Post removed.", status: :see_other
  rescue PostEditing::RevisionConflict
    flash.now[:alert] = "The post changed. Review the latest version before removing it."
    render :remove, status: :conflict
  end

  private

  def load_post
    @post = Post.visible_to(current_member).find(params[:id])
    return forbidden unless @post.member_id == current_member.id
    @forum = @post.topic.forum
    @photos = PostImage.for_page([@post]).fetch(@post.id, [])
  end
end
