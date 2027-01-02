class ReadingPlacesController < ApplicationController
  before_action :require_member
  before_action :load_place

  def update
    ids = params[:posts]
    return head :bad_request unless ids.is_a?(Array) && ids.size.between?(1, BoardSetting::PAGE_SIZES.max)
    return head :bad_request unless ids.all? { |id| id.is_a?(String) && id.match?(/\A[1-9]\d{0,17}\z/) }

    @place.seen!(ids, params[:revision])
    head :no_content
  end

  def unread
    @place.mark!(params[:post_id], unread: true)
    redirect_to forum_path(@topic.forum_id), notice: t("discussion.unread_saved"), status: :see_other
  end

  def through
    post = @place.mark!(params[:post_id], unread: false)
    redirect_to helpers.post_link(post), notice: t("discussion.read_saved"), status: :see_other
  end

  private

  def load_place
    @topic = Topic.visible_to(current_member).find(params[:topic_id])
    @place = ReadingPlace.new(current_member, @topic)
  end
end
