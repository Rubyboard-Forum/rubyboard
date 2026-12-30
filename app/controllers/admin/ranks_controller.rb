class Admin::RanksController < Admin::BaseController
  PAGE_SIZE = 20

  before_action :load_rank, except: %i[index create]

  def index
    @automatic = Rank.automatic.order(:minimum_posts)
    @special = Rank.special.order(:name)
    @counts = Member.where.not(rank_id: nil).group(:rank_id).count
    @rank ||= Rank.new
  end

  def create
    @rank = Rank.new
    save_rank(:index, t("admin_rank_holders.created"))
  end

  def edit
    return unless @rank.minimum_posts_in_database.nil?
    @members = holder_page.to_a
    @suggestions = member_suggestions
  end

  def update
    @rank.with_lock { save_rank(:edit, t("admin_rank_holders.saved")) }
  end

  def destroy
    @rank.with_lock do
      if params[:confirm_name] == @rank.name
        @rank.destroy!
        redirect_to admin_ranks_path, notice: t("admin_rank_holders.deleted"), status: :see_other
      else
        redirect_to rank_editor_path, alert: t("admin_rank_holders.name_required"), status: :see_other
      end
    end
  end

  def assign
    @rank.with_lock do
      return head :unprocessable_content unless @rank.special?
      @candidate = member_by_name
      unless @candidate
        return redirect_to rank_editor_path, alert: t("admin_rank_holders.active_required"), status: :see_other
      end

      if @candidate.rank_id?
        @previous_rank = @candidate.rank
        edit
        return render :edit, status: :conflict
      end

      @candidate.update!(rank: @rank)
      ImportedRankHolder.where(member: @candidate).delete_all
      redirect_to rank_editor_path, notice: t("admin_rank_holders.assigned", rank: @rank.name, name: @candidate.name), status: :see_other
    end
  end

  def remove
    @rank.with_lock do
      return head :unprocessable_content unless @rank.special?
      member = @rank.members.find(params[:member_id])
      member.update!(rank: nil)
      redirect_to rank_editor_path, notice: t("admin_rank_holders.removed", name: member.name), status: :see_other
    end
  end

  private

  # Keep the query literal and page the holder relation before loading any
  # members. Recount after mutations so a removed last row cannot strand the
  # owner on an empty page.
  def holder_page
    @query = params[:q].strip.first(24).presence if params[:q].is_a?(String)
    scope = @rank.members
    scope = scope.with_name_containing(@query) if @query
    @matched = scope.count
    set_pagination(@matched, per_page: PAGE_SIZE)
    @total = @query ? @rank.members.count : @matched
    @filters = { q: @query }.compact
    @listing = @page > 1 ? @filters.merge(page: @page) : @filters
    scope.order(Arel.sql("LOWER(members.name) ASC"), :id).offset(@offset).limit(PAGE_SIZE)
  end

  def rank_editor_path
    if @rank.minimum_posts_in_database.nil? && (params[:q].present? || params[:page].present?)
      holder_page
    else
      @listing = {}
    end
    edit_admin_rank_path(@rank, @listing)
  end

  def load_rank
    @rank = Rank.find(params[:id])
  end

  def save_rank(view, notice)
    fields = params.expect(rank: [:name, :minimum_posts])
    if params[:rank].key?(:minimum_posts)
      threshold = params[:rank][:minimum_posts]
      unless threshold.nil? || threshold == "" || threshold.to_s.match?(/\A[0-9]{1,7}\z/)
        @rank.assign_attributes(fields.except(:minimum_posts))
        @rank.errors.add(:minimum_posts, :whole_number_or_blank)
        raise ActiveRecord::RecordInvalid, @rank
      end
    end
    @rank.update!(fields)
    redirect_to rank_editor_path, notice: notice, status: :see_other
  rescue ActiveRecord::RecordInvalid, ActiveRecord::RecordNotUnique
    @rank.errors.add(:base, :name_or_threshold_taken) if @rank.errors.empty?
    view == :index ? index : edit
    render view, status: :unprocessable_content
  end
end
