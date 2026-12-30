class Admin::ImportedRanksController < Admin::BaseController
  PER_PAGE = 25
  before_action :load_source

  def index
    total = @ranks.count
    raise ActiveRecord::RecordNotFound if total.zero?

    @has_audit = ImportReference.exists?(source: @source, kind: "forum")
    set_pagination(total, per_page: PER_PAGE)
    @items = @ranks.order(:original_id).preload(:rank).offset(@offset).limit(PER_PAGE).to_a
    @pending = ImportedRankHolder.where(imported_rank_id: @items.map(&:id)).group(:imported_rank_id).count
    @current = Member.where(rank_id: @items.filter_map(&:rank_id)).group(:rank_id).count
  end

  def show
    prepare_review
  end

  def update
    item = @ranks.find(params[:id])
    return redisplay(:unconfirmed, :unprocessable_content) unless params[:confirm] == "1"

    item.adopt!(revision: params[:revision])
    redirect_to admin_imported_rank_path(@source, item, @filters), status: :see_other,
      notice: t("imported_ranks.adopted")
  rescue ImportedRank::Conflict
    redisplay(:conflict, :conflict)
  end

  private

  def load_source
    @source = params.fetch(:source)
    @ranks = ImportedRank.where(source: @source)
    list_page = params[:list_page].to_s.to_i
    @filters = list_page > 1 ? { list_page: list_page } : {}
  end

  def prepare_review
    # Keep the confirmation revision and the displayed membership in the same snapshot.
    ImportedRank.transaction do
      @item = @ranks.find(params[:id])
      unless @item.rank_id
        @outside_limits = @item.label.strip.length > 32 || @item.minimum_posts.to_i > Rank::MAX_POSTS
        @revision = @item.revision unless @outside_limits
      end
      @special = @item.rank ? @item.rank.special? : @item.minimum_posts.nil?
      if @special
        members = @item.rank ? @item.rank.members : Member.where(id: @item.holders.select(:member_id))
        @count = members.count
        set_pagination(@count, per_page: PER_PAGE)
        @names = members.order(:name, :id).offset(@offset).limit(PER_PAGE).pluck(:name)
      end
    end
  end

  def redisplay(error, status)
    prepare_review
    flash.now[:alert] = t("imported_ranks.#{error}")
    render :show, status: status
  end
end
