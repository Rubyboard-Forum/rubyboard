# The group editor and its membership actions share one filtered list.
# Recount after a removal so the redirect can't strand the owner on an
# empty last page. Never carry unrelated request parameters into links.
module Admin::MembershipListing
  PAGE_SIZE = 20

  private

  def membership_page
    @query = params[:q].strip.first(24).presence if params[:q].is_a?(String)
    scope = @group.memberships.joins(:member)
    scope = scope.merge(Member.with_name_containing(@query)) if @query
    @matched = scope.count
    set_pagination(@matched, per_page: PAGE_SIZE)
    @filters = { q: @query }.compact
    @listing = @page > 1 ? @filters.merge(page: @page) : @filters
    scope.order("LOWER(members.name) ASC", :member_id).offset(@offset).limit(PAGE_SIZE)
  end

  def group_editor_path
    membership_page if params[:q].present? || params[:page].present?
    edit_admin_group_path(@group, @listing || {})
  end
end
