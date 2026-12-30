class PersonalPhotosController < ApplicationController
  before_action :require_member

  PER_PAGE = 12

  def index
    @filters = params[:sort] == "largest" ? { sort: "largest" } : {}
    @used = PostImage.bytes_for(current_member)
    mine = Post.visible_to(current_member).where(member_id: current_member.id)
    photos = PostImage.where(member: current_member, post_id: mine.select(:id))
    @count = photos.count
    @pagination = Pagination.new(@count, per_page: PER_PAGE, requested: params[:page])
    records = photos.descriptions.select("length(jpeg) AS stored_bytes")
    records = records.order(stored_bytes: :desc) if @filters[:sort]
    @photos = records.order(created_at: :desc, id: :desc)
      .offset(@pagination.offset).limit(PER_PAGE).preload(post: { topic: :forum })
  end
end
