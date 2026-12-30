class Admin::ForumRulesController < Admin::BaseController
  PER_PAGE = 25
  before_action :load_rule, only: %i[edit update publish withdraw destroy]

  def index
    @source = params[:source] if params[:source].is_a?(String) && params[:source].match?(/\A[a-z0-9][a-z0-9_-]{0,39}\z/)
    scope = @source ? ForumRule.where(source: @source) : ForumRule.all
    set_pagination(scope.count, per_page: PER_PAGE)
    @items = scope.includes(:forum).order(:id).offset(@offset).limit(PER_PAGE)
  end

  def new
    forum = Forum.visible_to(current_member).find(params[:forum_id])
    existing = ForumRule.find_by(forum: forum)
    return redirect_to edit_admin_forum_rule_path(existing) if existing

    @rule = ForumRule.for_new_rule(forum)
    form_context
  end

  def create
    ForumRule.transaction do
      check_owner!
      forum = Forum.visible_to(current_member).find(params[:forum_id])
      @rule = ForumRule.for_new_rule(forum)
      @form_values = submitted_presentation
      @rule.prepare!(@form_values)
    end
    redirect_to edit_admin_forum_rule_path(@rule), notice: t("forum_rules.saved"), status: :see_other
  rescue ActiveRecord::RecordInvalid
    invalid(:new)
  rescue ActiveRecord::RecordNotUnique
    redirect_to new_admin_forum_rule_path(forum_id: params[:forum_id]), alert: t("forum_rules.conflict"), status: :see_other
  end

  def edit
    form_context
  end

  def update
    change_rule do
      @form_values = submitted_presentation
      @rule.prepare!(@form_values)
    end
    redirect_to edit_admin_forum_rule_path(@rule), notice: t("forum_rules.saved"), status: :see_other
  rescue ActiveRecord::RecordInvalid
    invalid(:edit)
  rescue ForumRule::Conflict, ActiveRecord::StaleObjectError
    conflict
  end

  def publish
    return confirmation_required unless params[:confirm] == "1"

    change_rule do
      raise ForumRule::Conflict unless audience_revision == params[:audience_revision]
      @rule.publish!(use_imported: params[:use_imported] == "1")
    end
    redirect_to edit_admin_forum_rule_path(@rule), notice: t("forum_rules.published"), status: :see_other
  rescue ForumRule::Conflict, ActiveRecord::StaleObjectError
    conflict
  end

  def withdraw
    return confirmation_required unless params[:confirm] == "1"

    change_rule { @rule.withdraw! }
    redirect_to edit_admin_forum_rule_path(@rule), notice: t("forum_rules.withdrawn"), status: :see_other
  rescue ForumRule::Conflict, ActiveRecord::StaleObjectError
    conflict
  end

  def destroy
    return confirmation_required unless params[:confirm] == "1"

    change_rule(editable: false) { @rule.destroy! }
    redirect_to admin_forum_rules_path, notice: t("forum_rules.cleared"), status: :see_other
  rescue ForumRule::Conflict, ActiveRecord::StaleObjectError
    conflict
  end

  private

  def load_rule
    @rule = ForumRule.find(params[:id])
  end

  def change_rule(editable: true)
    @rule.with_lock do
      check_owner!
      raise ForumRule::Conflict if editable && !@rule.editable?
      @rule.verify_version!(params[:version])
      yield
    end
  end

  def check_owner!
    raise ForumWrite::Forbidden unless ForumAccess.new(current_member).owner?
  end

  def submitted_presentation
    fields = params.expect(forum_rule: %i[mode title body link])
    mode = fields[:mode].to_s
    { "mode" => mode, "title" => fields[:title].to_s.strip,
      "body" => mode == "link" ? "" : fields[:body].to_s,
      "link" => mode == "link" ? fields[:link].to_s.strip : "" }
  end

  def form_context
    return unless @rule.editable?

    @form_values ||= @rule.candidate || { "mode" => "inline", "title" => "", "body" => "", "link" => "" }
    @guest_read = ForumAccess.new(nil).allowed?(@rule.forum, :read)
    @audience_revision = audience_revision
  end

  # Reconfirm if the forum's access policy or ancestry changes while its
  # rule is being reviewed. Normal forum permission changes still apply to
  # already-published rules just as to the discussions themselves.
  def audience_revision
    trail = @rule.forum.reload.trail
    grants = ForumGrant.where(forum_id: trail.map(&:id)).order(:id).as_json
    Digest::SHA256.hexdigest([trail.map { |forum| [forum.id, forum.name, forum.access_mode] }, grants].to_json)
  end

  def invalid(view)
    @rule.reload if @rule.persisted?
    form_context
    flash.now[:alert] = t("forum_rules.invalid")
    render view, status: :unprocessable_content
  end

  def conflict
    @rule.reload
    @form_values = nil
    form_context
    flash.now[:alert] = t("forum_rules.conflict")
    render :edit, status: :conflict
  end

  def confirmation_required
    form_context
    flash.now[:alert] = t("forum_rules.confirmation_required")
    render :edit, status: :unprocessable_content
  end
end
