module BoardOverview
  private

  def load_board_index
    @tree = ForumTree.new(current_member)
    @categories = Category.in_board_order
    # Keep genuinely empty categories without hinting at hidden forums.
    @categories = @categories.where(id: @tree.category_ids).or(@categories.where.not(id: Forum.select(:category_id)))
    @online = Member.online_for(current_member).order(:name).limit(20).select(:id, :name)
    @member_count = Member.directory.count
    @newest = Member.directory.order(created_at: :desc, id: :desc).first
  end
end
