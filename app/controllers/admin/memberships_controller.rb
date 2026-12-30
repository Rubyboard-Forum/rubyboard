class Admin::MembershipsController < Admin::BaseController
  include Admin::MembershipListing

  before_action :load_group

  def create
    member = member_by_name
    unless member
      return redirect_to group_editor_path, alert: t("admin_groups.active_required"), status: :see_other
    end

    @group.memberships.create!(member: member)
    redirect_to group_editor_path, notice: t("admin_groups.added", name: member.name, group: @group.name), status: :see_other
  rescue ActiveRecord::RecordInvalid, ActiveRecord::RecordNotUnique
    redirect_to group_editor_path, alert: t("admin_groups.already_joined"), status: :see_other
  end

  def destroy
    membership = @group.memberships.find(params[:id])
    name = membership.member.name
    membership.destroy!
    redirect_to group_editor_path, notice: t("admin_groups.removed", name: name, group: @group.name), status: :see_other
  end

  private

  def load_group
    @group = Group.find(params[:group_id])
  end
end
