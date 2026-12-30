class BoardsController < ApplicationController
  before_action :require_member, only: :mark_read

  before_action :require_staff, only: :preview

  def preview
    preview_extension!(params[:id])
    show
    render :show
  end

  def show
    @tree = ForumTree.new(current_member)
    @categories = Category.in_board_order
    # Keep genuinely empty categories without hinting at hidden forums.
    @categories = @categories.where(id: @tree.category_ids).or(@categories.where.not(id: Forum.select(:category_id)))
    @online = Member.online_for(current_member).order(:name).limit(20).select(:id, :name)
    @member_count = Member.directory.count
    @newest = Member.directory.order(created_at: :desc, id: :desc).first
    public_page(root_path)
  end

  def faq
    @registration = Member.registration_mode
    public_page(faq_path)
  end

  def mark_read
    ReadMark.catch_up(current_member)
    redirect_to root_path, notice: "All forums marked as read.", status: :see_other
  end

  def search
    @search = PostSearch.new(current_member, params)
    @query = @search.query
    @posts = @search.posts
    @forums = Forum.visible_to(current_member).order(:name)
  end
end
