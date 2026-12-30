class Admin::GroupsController < Admin::BaseController
  include Admin::MembershipListing

  before_action :load_group, only: %i[edit update destroy]

  def index
    @groups = Group.order(:name)
    @counts = Membership.group(:group_id).count
    @group ||= Group.new
  end

  def create
    @group = Group.new(group_params)
    save_group(:index, t("admin_groups.created"))
  end

  def edit
    @memberships = membership_page.preload(:member).to_a
    @total = @query ? @group.memberships.count : @matched
    @suggestions = member_suggestions
    @grants = @group.forum_grants.includes(:forum)
  end

  def update
    @group.assign_attributes(group_params)
    save_group(:edit, t("admin_groups.saved"))
  end

  def destroy
    @group.with_lock do
      if params[:confirm_name] == @group.name
        @group.destroy!
        redirect_to admin_groups_path, notice: t("admin_groups.deleted"), status: :see_other
      else
        redirect_to group_editor_path, alert: t("admin_groups.confirm_exact"), status: :see_other
      end
    end
  end

  private

  def load_group
    @group = Group.find(params[:id])
  end

  def group_params
    params.expect(group: [:name, :badge, :color])
  end

  def save_group(view, notice)
    @group.save!
    redirect_to group_editor_path, notice: notice, status: :see_other
  rescue ActiveRecord::RecordInvalid, ActiveRecord::RecordNotUnique
    @group.errors.add(:name, :taken) if @group.errors.empty?
    view == :index ? index : edit
    render view, status: :unprocessable_content
  end
end
