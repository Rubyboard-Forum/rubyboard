class PostEditLocksController < ApplicationController
  before_action :require_member, :load_post

  def edit
  end

  def update
    @reason = params[:reason] if params[:reason].is_a?(String)
    unless %w[0 1].include?(params[:locked])
      flash.now[:alert] = t("post_flags.invalid_choice")
      return render :edit, status: :unprocessable_content
    end

    locked = params[:locked] == "1"
    changed = @post.change_edit_lock!(current_member, locked: locked, revision: params[:revision], reason: @reason)
    notice = if changed
      t(locked ? "post_flags.locked" : "post_flags.unlocked")
    else
      t("post_flags.unchanged")
    end
    redirect_to helpers.post_link(@post), notice: notice, status: :see_other
  rescue PostEditing::RevisionConflict
    ForumAccess.invalidate!
    Post.uncached { load_post }
    flash.now[:alert] = t("post_flags.changed")
    render :edit, status: :conflict
  rescue ActiveRecord::RecordInvalid
    flash.now[:alert] = t("post_flags.reason_required")
    render :edit, status: :unprocessable_content
  end

  private

  def load_post
    @post = Post.visible_to(current_member).find(params[:post_id])
    raise ForumWrite::Forbidden unless @post.staff_editable_by?(current_member)
  end
end
