# Sitemaps are always a guest view, even when requested by an owner.
# Each part lists entry points. The discussion itself links to later pages.
class PublicSitemap
  PART_SIZE = 5_000

  def initialize
    @forums = Forum.visible_to(nil)
    @topics = Topic.visible_to(nil).where(id: Post.select(:topic_id))
  end

  def parts
    return enum_for(:parts) unless block_given?

    # The first forums part always contains the index and FAQ.
    [1, count_parts(@forums)].max.times { |i| yield "forums", i + 1 }
    count_parts(@topics).times { |i| yield "topics", i + 1 }
  end

  def ids(section, page)
    scope = case section
    when "forums" then @forums
    when "topics" then @topics
    else raise ActiveRecord::RecordNotFound
    end
    raise ActiveRecord::RecordNotFound unless page.positive?

    list = scope.order(:id).offset((page - 1) * PART_SIZE).limit(PART_SIZE).pluck(:id)
    raise ActiveRecord::RecordNotFound if list.empty? && !(section == "forums" && page == 1)
    list
  end

  private

  def count_parts(scope) = (scope.count + PART_SIZE - 1) / PART_SIZE
end
