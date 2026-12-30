class Admin::ImportAccessController < Admin::BaseController
  PER_PAGE = 25

  def show
    @source = request.path_parameters.fetch(:source)
    raise ActiveRecord::RecordNotFound unless /\A[a-z0-9][a-z0-9_-]{0,39}\z/.match?(@source)
    return head :bad_request unless valid_query?

    Forum.transaction do
      refs = ImportReference.where(source: @source, kind: "forum")
      raise ActiveRecord::RecordNotFound unless refs.where(local_id: Forum.select(:id)).exists?
      @native_engine = BoardMove::Guide::PROFILES[MoveReceipt.where(source: @source).pick(:engine)]
      @access_snapshot_counts = ImportedHistory.access_snapshot_counts(@source)

      if params.key?(:member_name)
        @member = exact_account(params[:member_name])
        unless @member
          flash.now[:alert] = "Enter the exact name of an existing local account."
          return render :show, status: :unprocessable_content
        end
      end

      @readers = [[nil, ForumAccess.new(nil, explain: true)]]
      if @member
        @member_access = ForumAccess.new(@member, explain: true)
        @readers << [@member.name, @member_access] if @member_access.signed_in?
      end

      set_pagination(refs.count, per_page: PER_PAGE)
      @links = refs.order(:original_id).offset(@offset).limit(PER_PAGE).pluck(:original_id, :local_id)
      @forums = Forum.where(id: @links.map(&:last)).index_by(&:id)
      @parent_names = parent_names
    end
  end

  private

  def valid_query?
    (request.query_parameters.keys - %w[member_name page]).empty? &&
      (!params.key?(:page) || /\A[1-9]\d{0,9}\z/.match?(params[:page].to_s))
  end

  # Include dormant imports and suspended accounts. ForumAccess independently
  # decides whether this account can have a signed-in row.
  def exact_account(value)
    return unless value.is_a?(String) && /\A[a-zA-Z0-9][a-zA-Z0-9_.-]{1,23}\z/.match?(value)
    Member.select(:id, :name).find_by("LOWER(name) = ?", value.downcase)
  end

  def parent_names
    ids = @forums.values.flat_map do |forum|
      @readers.flat_map do |_, access|
        access.explanation(forum)&.values_at(:inherited_from, :restricted_by)
      end
    end
    Forum.where(id: ids.compact.uniq).pluck(:id, :name).to_h
  end
end
