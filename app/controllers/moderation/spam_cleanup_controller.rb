class Moderation::SpamCleanupController < ApplicationController
  include Moderation::SpamCleanupNavigation

  before_action :require_member
  before_action :require_moderator

  rescue_from SpamCleanup::Changed, PostRemoval::Conflict do
    redirect_to spam_cleanup_path(**member_filters), alert: t("spam_cleanup.changed", locale: current_member.locale),
      status: :see_other
  end

  def index
    @member_name = params[:member_name].to_s.strip.first(100)
    return if @member_name.blank? && params[:member_id].blank?

    member = if params[:member_id].present?
      Member.find_by(id: member_filters[:member_id])
    else
      Member.find_by("LOWER(name) = ?", @member_name.downcase)
    end
    scope = SpamCleanup.scope_for(current_member, member) if member
    if scope&.exists?
      @member = member
      set_pagination(scope.count, per_page: SpamCleanup::MAX)
      @posts = scope.preload(:member, topic: :forum).order(created_at: :desc, id: :desc).offset(@offset).limit(SpamCleanup::MAX).to_a
      attachments = SpamCleanup.published_attachments(current_member, @posts)
      @list_token = SpamCleanup.list_token(current_member, @posts, attachments: attachments)
      load_media_counts(@posts, attachments)
    else
      flash.now[:alert] = t("spam_cleanup.no_posts")
    end
  end

  def selection
    if params[:ids].blank?
      return redirect_to spam_cleanup_path(**member_filters), alert: t("spam_cleanup.choose_posts"), status: :see_other
    end
    @selection = SpamCleanup.select(current_member, params[:ids], params[:list_token])
    prepare_selection
  end

  def create
    receipt = SpamCleanup.commit!(current_member, params[:token], reason)
    redirect_to spam_cleanup_batch_path(receipt, posts_page: cleanup_page(:page)),
      notice: t("spam_cleanup.deleted"), status: :see_other
  rescue ActiveRecord::RecordInvalid => error
    @selection = SpamCleanup.new(current_member, SpamCleanup.verify(current_member, "selection", params[:token]))
    prepare_selection
    flash.now[:alert] = error.record.errors.full_messages.to_sentence
    render :selection, status: :unprocessable_content
  end

  private

  # Return parameters only supply navigation after an expired selection.
  # The signed selection determines the author and posts for every action.
  def member_filters
    id = params[:member_id].to_s
    return {} unless /\A[1-9][0-9]{0,18}\z/.match?(id) && id.to_i < 2**63

    { member_id: id.to_i, page: cleanup_page(:page) }.compact
  end

  def prepare_selection
    @posts_page = cleanup_page(:page)
    @member_id = @selection.posts.first.member_id
    load_media_counts(@selection.posts, @selection.published_attachments)
  end

  def load_media_counts(posts, attachments)
    readable = Post.visible_to(current_member).where(id: posts.map(&:id)).select(:id)
    @photo_counts = PostImage.where(post_id: readable).group(:post_id).count
    @attachment_counts = attachments.transform_values(&:size)
  end

  def reason
    params[:reason].is_a?(String) ? params[:reason].strip : ""
  end
end
