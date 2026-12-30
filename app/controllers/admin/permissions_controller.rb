class Admin::PermissionsController < Admin::BaseController
  MODE_NAMES = { "inherit" => "Inherit", "public" => "Public", "members" => "Members only",
    "staff" => "Staff only", "groups" => "Selected groups" }.freeze
  RIGHTS = { view: "View", read: "Read", create_topic: "New topic", reply: "Reply",
    edit: "Edit own", moderate: "Moderate" }.freeze

  before_action :load_forum, only: %i[edit update]
  before_action :load_board, only: %i[index preview]

  def index
  end

  def edit
    build_rules
  end

  def update
    @forum.with_lock(requires_new: true) do
      raise ForumWrite::Forbidden unless ForumAccess.new(current_member).owner?
      build_rules
      if params[:revision] != @revision
        flash.now[:alert] = t("admin_permissions.stale")
        return render :edit, status: :conflict
      end

      unless MODE_NAMES.key?(params[:access_mode]) && read_rules
        build_rules
        flash.now[:alert] = t("admin_permissions.invalid")
        return render :edit, status: :unprocessable_content
      end

      guest_access = GuestAccessChange.new
      @previous_mode = @forum.access_mode
      @mode = params[:access_mode]
      apply_rules
      guest_access.compare!
      @guest_changes = guest_access.changes
      context = ["permissions", @forum.id, @revision, @mode, @rows.transform_values { |row| row[:rights] }]
      @confirmation = guest_access.confirmation(actor: current_member, context: context, submitted: params[:confirmation])
      if @confirmation
        raise ActiveRecord::Rollback
      end
    end
    if @confirmation
      flash.now[:alert] = t("admin_permissions.confirm.stale") if params[:confirmation].present?
      return render :confirm, status: (params[:confirmation].present? ? :conflict : :ok)
    end

    redirect_to admin_permissions_path(anchor: helpers.dom_id(@forum)), notice: t("admin_permissions.saved"), status: :see_other
  rescue ActiveRecord::RecordInvalid => error
    flash.now[:alert] = error.record.errors.full_messages.to_sentence(
      words_connector: t("admin_permissions.errors.words_connector"),
      two_words_connector: t("admin_permissions.errors.two_words_connector"),
      last_word_connector: t("admin_permissions.errors.last_word_connector"))
    render :edit, status: :unprocessable_content
  end

  def preview
    @suggestions = member_suggestions
    @member = member_by_name
    if params[:member_name].present? && !@member
      flash.now[:alert] = t("admin_permissions.active_member")
      return render :preview, status: :unprocessable_content
    end
    @access = ForumAccess.new(@member, explain: true)
    @forum_names = Forum.pluck(:id, :name).to_h
    @group_names = Group.pluck(:id, :name).to_h
  end

  private

  def apply_rules
    @forum.update!(access_mode: @mode)
    @forum.forum_grants.delete_all
    ForumAccess.invalidate!
    @rows.each_value do |row|
      next unless enabled_row?(row) && row[:rights] != row[:default]

      @forum.forum_grants.create!(audience: row[:audience], group: row[:group],
        **row[:rights].transform_keys { |right| "can_#{right}" })
    end
  end

  def load_forum
    @forum = Forum.find(params[:id])
  end

  def load_board
    children = Forum.in_board_order.group_by { |forum| [forum.category_id, forum.parent_id] }
    @categories = Category.in_board_order.index_with do |category|
      rows = []
      pending = children.fetch([category.id, nil], []).reverse.map { |forum| [forum, 0] }
      until pending.empty?
        forum, level = pending.pop
        rows << [forum, level]
        children.fetch([category.id, forum.id], []).reverse_each { |child| pending << [child, level + 1] }
      end
      rows
    end
  end

  def build_rules
    @mode = @forum.access_mode
    grants = @forum.forum_grants.reload.index_by { |row| [row.audience, row.group_id] }
    @rows = {}
    audiences = [["guests", nil], ["members", nil]] + Group.order(:id).map { |group| ["group", group] }
    audiences.each do |audience, group|
      grant = grants[[audience, group&.id]]
      key = group ? "group_#{group.id}" : audience
      actions = case audience
      when "guests" then ForumAccess::GUEST_DEFAULT
      when "members" then ForumAccess::MEMBER_DEFAULT
      else []
      end
      defaults = RIGHTS.keys.index_with { |right| actions.include?(right) }
      @rows[key] = { audience: audience, group: group, default: defaults,
        rights: grant ? RIGHTS.keys.index_with { |right| grant["can_#{right}"] } : defaults.dup }
    end
    # Compare against a freshly loaded matrix under the forum lock on submit.
    @revision = Digest::SHA256.hexdigest([@forum.id, @forum.parent_id, @mode,
      @rows.map { |key, row| [key, row[:group]&.name, row[:rights]] }].to_json)
  end

  def enabled_row?(row)
    case @mode
    when "public" then true
    when "members" then row[:audience] != "guests"
    when "groups" then row[:audience] == "group"
    else false
    end
  end

  def read_rules
    rules = params[:rules]
    return false unless rules.is_a?(ActionController::Parameters) && rules.keys.sort == @rows.keys.sort

    @rows.all? do |key, row|
      submitted = rules[key]
      next false unless submitted.is_a?(ActionController::Parameters) && submitted.keys.sort == RIGHTS.keys.map(&:to_s).sort

      RIGHTS.keys.all? do |right|
        value = submitted[right]
        next false unless %w[0 1].include?(value)
        row[:rights][right] = value == "1"
        true
      end
    end
  end
end
