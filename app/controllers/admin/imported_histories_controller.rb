class Admin::ImportedHistoriesController < Admin::BaseController
  PER_PAGE = 30

  def index
    @source = params[:source]
    refs = ImportReference.where(source: @source)
    raise ActiveRecord::RecordNotFound unless refs.exists?(kind: "forum")

    @kind = params[:kind].presence
    if @kind && !ImportedHistory.reviewable_kind?(@kind)
      raise ActiveRecord::RecordNotFound
    end

    history = ImportedHistory.reviewable.where(source: @source)
    @counts = history.group(:kind).count
    @total = @counts.values.sum
    set_pagination(@kind ? @counts.fetch(@kind, 0) : @total, per_page: PER_PAGE)
    history = history.where(kind: @kind) if @kind

    # Keep sealed content and account references out of the web request.
    @records = history.select(:id, :engine, :kind, :original_table, :original_id, :occurred_at, :post_id)
                      .recent.offset(@offset).limit(PER_PAGE).load
    @post_ids = Post.visible_to(current_member).where(id: @records.filter_map(&:post_id))
                    .where(id: refs.where(kind: "post").select(:local_id)).ids.to_set
  end
end
