# Work on the whole branch under the caller's forum lock. Never move a
# descendant by itself as a side effect of moving its parent.
class ForumPlacement
  attr_reader :selection, :branch_size, :topic_count, :original, :destination, :context

  def initialize(forum)
    @forum = forum
    @categories = Category.in_board_order.index_by(&:id)
    @forums = Forum.in_board_order.index_by(&:id)
    @children = @forums.values.group_by(&:parent_id)
    @selection = forum.parent_id&.to_s || "category:#{forum.category_id}"
  end

  def options
    @categories.values.map do |category|
      top = I18n.t("member_forms.top_level", category: category.name)
      rows = [[top, "category:#{category.id}"]]
      roots = children(nil).select { |entry| entry.category_id == category.id }
      queue = roots.reverse.map { |root| [root, root.name] }
      until queue.empty?
        forum, path = queue.pop
        next if forum.id == @forum.id

        rows << [path, forum.id.to_s]
        children(forum.id).reverse_each { |child| queue << [child, "#{path} › #{child.name}"] }
      end
      [category.name, rows]
    end
  end

  def move!(selection, attributes)
    raise "Forum movement requires a transaction" unless Forum.connection.transaction_open?

    @selection = selection
    category, parent = resolve(selection)
    branch = descendants
    invalid! if parent && branch.include?(parent.id)
    previous = @forum.parent_id
    @original = path_to(@forum.category, previous)
    @destination = path_to(category, parent&.id)
    @changed = @forum.category_id != category.id || previous != parent&.id

    if @changed
      @branch_size = branch.size
      @topic_count = Topic.where(forum_id: branch).count
      @context = review_context(branch, previous, parent&.id)
    end
    if category.id != @forum.category_id
      # Category is a grouping. Child order, parent links, policy and
      # discussion IDs survive. An invalid root edit rolls this back too.
      Forum.where(id: branch.drop(1)).update_all(category_id: category.id) if branch.size > 1
    end
    @forum.update!(attributes.merge(category: category, parent: parent))
  end

  def changed? = !!@changed

  private

  def children(id) = @children.fetch(id, [])

  def resolve(value)
    if value.is_a?(String) && value.match?(/\Acategory:[1-9]\d{0,18}\z/)
      [@categories.fetch(value.delete_prefix("category:").to_i) { invalid! }, nil]
    elsif value.is_a?(String) && value.match?(/\A[1-9]\d{0,18}\z/)
      parent = @forums.fetch(value.to_i) { invalid! }
      [@categories.fetch(parent.category_id), parent]
    else
      invalid!
    end
  end

  def descendants
    seen = Set.new([@forum.id])
    branch = [@forum.id]
    branch.each do |id|
      children(id).each do |child|
        invalid! unless child.category_id == @forum.category_id && seen.add?(child.id)
        branch << child.id
      end
    end
    branch
  end

  def ancestors(id)
    chain = []
    while id
      parent = @forums.fetch(id) { invalid! }
      invalid! if chain.include?(parent)
      chain << parent
      id = parent.parent_id
    end
    chain.reverse
  end

  def path_to(category, id)
    [category.name, *ancestors(id).map(&:name)].join(" › ")
  end

  def review_context(branch, old_parent, new_parent)
    ids = branch | ancestors(old_parent).map(&:id) | ancestors(new_parent).map(&:id)
    rows = ids.sort.map do |id|
      forum = @forums.fetch(id)
      [id, forum.name, forum.parent_id, forum.category_id, forum.access_mode]
    end
    rules = ForumGrant.where(forum_id: ids).order(:id).map(&:attributes)
    [original, destination, rows, rules, topic_count]
  end

  def invalid!
    @forum.errors.add(:base, I18n.t("structure.location_invalid"))
    raise ActiveRecord::RecordInvalid, @forum
  end
end
