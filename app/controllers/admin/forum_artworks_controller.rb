class Admin::ForumArtworksController < Admin::BaseController
  def index
    @source = params.fetch(:source)
    items = ForumArtwork.catalog.where(source: @source)
    raise ActiveRecord::RecordNotFound unless items.exists?
    set_pagination(items.count(:all), per_page: 24)
    @items = items.order(:kind, :picker_row, :position, :id).offset(@offset).limit(24).to_a
    @linked = ForumArtworkLink.where(forum_artwork_id: @items.map(&:id)).group(:forum_artwork_id).count
    @sets = ForumArtworkVariant.where(forum_artwork_id: @items.map(&:id)).group(:forum_artwork_id).count
    @forums = Forum.where(id: @items.filter_map(&:forum_id)).pluck(:id, :name).to_h
  end

  def preview
    art = ForumArtwork.select(:id, :preview).find(params[:id])
    no_store
    send_data art.preview, disposition: "inline", type: "image/png"
  end

  def update
    art = ForumArtwork.find(params[:id])
    return head :unprocessable_content unless %w[show hide].include?(params[:visibility])
    back = admin_forum_artworks_path(art.source, page: params[:page].to_i.clamp(1, 100000), anchor: "art-#{art.id}")
    art.set_published!(params[:visibility] == "show")
    redirect_to back, status: :see_other, notice: t("artwork.saved")
  rescue ForumArtwork::Conflict => error
    redirect_to back, status: :see_other, alert: t("artwork.#{error.message}")
  end
end
