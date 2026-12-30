class MemberDirectory
  PER_PAGE = 25
  INITIALS = ["0-9", *("A".."Z")].freeze
  SORTS = %w[name newest posts].freeze
  attr_reader :name, :initial, :sort, :count, :page, :pages, :members, :online_ids, :latest

  def initialize(viewer, params)
    @name = params[:name].to_s.strip.first(24)
    @initial = params[:initial].to_s.upcase.presence_in(INITIALS)
    @sort = params[:sort].to_s.presence_in(SORTS) || "name"

    matches = matching_members
    @count = matches.count
    pagination = Pagination.new(count, per_page: PER_PAGE, requested: params[:page])
    @page = pagination.page
    @pages = pagination.pages
    visible = Post.visible_to(viewer)
    @members = ordered_members(matches, visible).preload(:groups)
      .offset(pagination.offset).limit(PER_PAGE).to_a
    @online_ids = Member.online_for(viewer).where(id: members.map(&:id)).pluck(:id).to_set
    @latest = visible.where(id: members.filter_map(&:latest_id)).preload(:topic).index_by(&:id)
  end

  def filters
    { name: name, initial: initial, sort: (sort unless sort == "name") }.compact_blank
  end

  private

  def matching_members
    members = Member.directory
    members = members.with_name_containing(name) if name.present?
    return members unless initial
    return members.where("substr(members.name, 1, 1) BETWEEN '0' AND '9'") if initial == "0-9"

    members.where("upper(substr(members.name, 1, 1)) = ?", initial)
  end

  def ordered_members(matches, visible)
    # Filter before tallying. A private reply must not affect ranks or order.
    authored = visible.where(Post.arel_table[:member_id].eq(Member.arel_table[:id]))
    total = authored.counted.select("COUNT(*)").arel.as("visible_count")
    latest = authored.select(:id).order(created_at: :desc, id: :desc).limit(1).arel.as("latest_id")
    list = matches.select("members.*", total, latest)
    list = list.order(created_at: :desc) if sort == "newest"
    list = list.order("visible_count DESC") if sort == "posts"
    list.order("LOWER(members.name) ASC", :id)
  end
end
