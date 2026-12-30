class ForumBansController < ApplicationController
  before_action :require_member
  before_action :load_post, only: %i[new create]
  before_action :load_ban, only: %i[edit update]

  def index
    return forbidden if forum_access.ids_for(:moderate).empty? && !forum_access.owner?
    @page = params[:page].to_s.to_i.clamp(1, 100_000)
    @bans = bans.includes(:member, :forum, moderation_event: :actor).order(moderation_event_id: :desc)
      .offset((@page - 1) * 25).limit(26).to_a
  end

  def new
    return unless (ban = bans.find_by(forum: @forum, member: @post.member))

    redirect_to edit_forum_ban_path(ban)
  end

  def create
    ForumBan.impose!(actor: current_member, post: @post, revision: params[:revision], duration: params[:duration],
      confirm_name: params[:confirm_name], reason: reason)
    redirect_to post_path(@post), status: :see_other, notice: t("moderation_forms.ban_applied", forum: @forum.name)
  rescue ActiveRecord::RecordInvalid => error
    flash.now[:alert] = error.record.errors.full_messages.to_sentence
    render :new, status: :unprocessable_content
  rescue ForumBan::Conflict
    conflict
  end

  def edit
  end

  def update
    @ban.lift!(actor: current_member, revision: params[:revision], reason: reason)
    redirect_to forum_bans_path, status: :see_other, notice: t("moderation_forms.ban_lifted")
  rescue ActiveRecord::RecordInvalid => error
    flash.now[:alert] = error.record.errors.full_messages.to_sentence
    render :edit, status: :unprocessable_content
  rescue ForumBan::Conflict
    conflict
  end

  private

  def reason
    params[:reason].is_a?(String) ? params[:reason].strip : ""
  end

  def bans
    ForumBan.active.where(forum_id: forum_access.ids_for(:moderate))
  end

  def load_post
    @post = Post.visible_to(current_member).find(params[:post_id])
    @forum = @post.topic.forum
    ForumBan.check_target!(forum_access, @post)
  end

  def load_ban
    @ban = bans.find(params[:id])
    forbidden unless forum_access.can_moderate_member?(@ban.member, @ban.forum)
  end

  def conflict
    access_error(:conflict, t("moderation_forms.review_this_ban"), t("moderation_forms.ban_changed"))
  end
end
