class Admin::SpamRulesController < Admin::BaseController
  before_action :listing
  PER_PAGE = 20

  def index
    scope = SpamRule.originals
    scope = scope.where(kind: @filters[:kind]) if @filters[:kind]
    scope = scope.where(id: SpamRule.select(:imported_history_id)) if @filters[:local]
    set_pagination(scope.count, per_page: PER_PAGE)
    @entries = scope.order(:id).offset(@offset).limit(PER_PAGE).to_a
    @copies = SpamRule.where(imported_history_id: @entries.map(&:id)).index_by(&:imported_history_id)
  end

  # URLs use the imported record's local ID, never a native row number.
  def show
    load_rule
  end

  def update
    SpamRule.uncached do
      SpamRule.transaction do
        load_rule
        raise ActiveRecord::RecordNotFound unless @original.eligible
        raise ActiveRecord::StaleObjectError.new(@rule, "update") unless params[:revision] == @rule.revision
        if @rule.new_record? && params[:approved_id] != @entry.id.to_s
          @rule.errors.add(:base, t("spam_rules.confirm_required"))
          raise ActiveRecord::RecordInvalid, @rule
        end
        fields = params.expect(spam_rule: %i[literal enabled])
        raise ActionController::BadRequest unless fields[:literal].is_a?(String) && %w[0 1].include?(fields[:enabled])
        @rule.editor = current_member
        @rule.update!(literal: fields[:literal], enabled: fields[:enabled] == "1")
      end
    end
    redirect_to admin_spam_rule_path(@entry, @listing), notice: t("spam_rules.saved"), status: :see_other
  rescue ActiveRecord::StaleObjectError, ActiveRecord::RecordNotUnique
    load_rule
    flash.now[:alert] = t("spam_rules.changed")
    render :show, status: :conflict
  rescue ActiveRecord::RecordInvalid
    render :show, status: :unprocessable_content
  end

  private

  def listing
    @paused = !SpamSetting.current.enabled?
    kind = params[:kind]
    raise ActiveRecord::RecordNotFound if kind && !SpamRule::KINDS.include?(kind)
    @filters = { kind: kind, local: ("1" if params[:local] == "1") }.compact
    @listing = @filters.merge(page: params[:page].to_s[/\A[1-9]\d{0,8}\z/]).compact
  end

  def load_rule
    raise ActiveRecord::RecordNotFound unless params[:id].match?(/\A[1-9]\d{0,18}\z/)
    @entry = SpamRule.originals.find(params[:id])
    @original = SpamRule.original(@entry)
    @rule = SpamRule.find_by(imported_history_id: @entry.id) ||
      SpamRule.new(imported_history: @entry, kind: @entry.kind, literal: @original.literal)
    @edits = @rule.edits.order(id: :desc).includes(:editor).limit(20) if @rule.persisted?
  end
end
