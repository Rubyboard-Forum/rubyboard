class ForumsController < ApplicationController
  before_action :require_staff, only: [:edit, :update]
  before_action :require_member, only: :mark_read
  before_action :load_forum

  def show
    preview_skin
    @muted = ForumMute.exists?(forum: @forum, member: current_member) if current_member
    @watching = ForumWatch.exists?(forum: @forum, member: current_member) if current_member
    @tree = ForumTree.new(current_member) if Forum.listed_for(current_member).exists?(parent_id: @forum.id)
    @topic_filters = {}
    topics = filter_addon_topics(filtered_topics)
    @list = TopicList.new(topics, current_member, params[:page], per_page: board_config.topics_per_page)
    public_page(forum_path(@forum), page: @list.page) if @topic_filters.empty?
  end

  def mark_read
    ReadMark.catch_up(current_member, forum: @forum)
    redirect_to @forum, status: :see_other, notice: t("member_forms.forum_read", forum: @forum.name)
  end

  def edit
    @placement ||= ForumPlacement.new(@forum)
  end

  def update
    @fields = params.expect(forum: [:name, :description, :parent_id, :location]).to_h
    @forum.with_lock(requires_new: true) do
      raise ForumWrite::Forbidden unless ForumAccess.new(current_member).owner?
      guest_access = GuestAccessChange.new
      context = ["forum", @forum.id, @forum.name, @forum.description, @forum.parent_id,
        @forum.category_id, @forum.access_mode, @fields.transform_values(&:to_s).sort]
      if @fields.key?(:location)
        @placement = ForumPlacement.new(@forum)
        @placement.move!(@fields[:location], @fields.slice(:name, :description))
        @old_parent, @new_parent = @placement.original, @placement.destination
        context << @placement.context
      else
        # Older edit forms can only change parents within their own category.
        @old_parent = @forum.parent&.name || @forum.category.name
        @forum.update!(@fields)
        @new_parent = @forum.parent&.name || @forum.category.name
      end
      guest_access.compare!
      @guest_changes = guest_access.changes
      @confirmation = guest_access.confirmation(actor: current_member, context: context,
        submitted: params[:confirmation], required: @placement&.changed?)
      if @confirmation
        raise ActiveRecord::Rollback
      end
    end
    if @confirmation
      @forum.reload
      flash.now[:alert] = t("member_forms.structure_changed") if params[:confirmation].present?
      return render :confirm, status: (params[:confirmation].present? ? :conflict : :ok)
    end

    redirect_to @forum, notice: t("member_forms.forum_updated"), status: :see_other
  rescue ActiveRecord::RecordInvalid
    edit
    render :edit, status: :unprocessable_content
  end

  private

  def filtered_topics
    topics = Topic.visible_to(current_member).listed_in(@forum)
    return topics unless TopicPrefix.table_exists?

    used = TopicLabel.where(topic_id: topics.reorder(nil).select(:id)).select(:topic_prefix_id)
    choices = @forum.topic_prefixes
    @prefixes = choices.current.or(choices.where(id: used)).listed.to_a
    return topics unless params[:prefix].present?

    prefix = @prefixes.find { |item| item.id.to_s == params[:prefix] } or raise ActiveRecord::RecordNotFound
    @topic_filters[:prefix] = prefix.id
    topics.where(forum: @forum, id: prefix.topic_labels.select(:topic_id))
  end

  def load_forum
    @forum = Forum.visible_to(current_member).find(params[:id])
  end
end
