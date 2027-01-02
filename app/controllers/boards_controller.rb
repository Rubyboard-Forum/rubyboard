class BoardsController < ApplicationController
  include BoardOverview

  before_action :require_member, only: :mark_read

  before_action :require_staff, only: :preview

  def preview
    preview_extension!(params[:id])
    show
    render :show
  end

  def show
    load_board_index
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
    return render_topic_matches if request.format.json? && @search.topic
    @forums = Forum.visible_to(current_member).order(:name)
  end

  private

  def render_topic_matches
    posts = @posts.limit(5).to_a
    ignored = MemberIgnore.collapsed_post_ids(current_member, posts)
    results = posts.map do |post|
      excerpt = if ignored.include?(post.id)
        t("reading_discovery.collapsed_result")
      else
        helpers.search_excerpt(post, @query)
      end
      { author: post.member.name, path: post_path(post), excerpt: excerpt }
    end
    render json: { matches: results, count: @search.count, label: t("reading_discovery.result_count", count: @search.count) }
  end
end
