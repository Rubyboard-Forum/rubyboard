# Canonical query values used by the moderation log and links back from
# related cases. A return context can only describe another log search.
class Moderation::LogFilters
  ID_MAX = 2**63 - 1
  ACTION = /\A[a-z][a-z0-9_]{0,49}\z/
  TARGETS = %w[Post Topic].freeze
  attr_reader :filters, :page

  def self.from_context(params)
    new(params, prefix: "log_") if params[:log_return] == "1"
  end

  def initialize(params, prefix: "")
    @params, @prefix, @filters = params, prefix, {}
    @invalid = false
    select(:filter, %w[hidden all])
    @filters.delete(:filter) if @filters[:filter] == "all"
    actor = value(:actor)
    if actor.present?
      if actor.length <= 24 && actor.valid_encoding? && !actor.match?(/[[:cntrl:]]/)
        @filters[:actor] = actor
      else
        @invalid = true
      end
    end
    number(:forum_id)
    action = value(:event_action)
    if action.present?
      if ACTION.match?(action)
        @filters[:event_action] = action
      else
        @invalid = true
      end
    end
    select(:target_type, TARGETS)
    number(:target_id, prefix: "#")
    requested_page = @params["#{@prefix}page"]
    @page = requested_page.to_i if requested_page.is_a?(String) && /\A[1-9][0-9]{0,9}\z/.match?(requested_page) &&
      requested_page.to_i.between?(2, 2**32 - 1)
  end

  def invalid? = @invalid
  def filtered? = @invalid || @filters.except(:filter).any?
  def hidden? = @filters[:filter] == "hidden"

  def apply(scope, forum_ids:)
    forum = @filters[:forum_id]
    @invalid = true if forum && !forum_ids.include?(forum)
    return scope.none if invalid?

    scope = scope.where(id: Post.removed.select(:removal_event_id)) if hidden?
    scope = scope.where(actor_id: Member.with_name_containing(@filters[:actor]).select(:id)) if @filters[:actor]
    scope = scope.where(forum_id: forum).or(scope.where(related_forum_id: forum)) if forum
    scope = scope.where(action: @filters[:event_action]) if @filters[:event_action]
    scope = scope.where(target_type: @filters[:target_type]) if @filters[:target_type]
    scope = scope.where(target_id: @filters[:target_id]) if @filters[:target_id]
    scope
  end

  def url_params(page: @page)
    @filters.merge(page: (page if page && page > 1)).compact
  end

  def context_params(page: @page)
    url_params(page: page).transform_keys { |key| "log_#{key}".to_sym }.merge(log_return: "1")
  end

  private

  def value(key)
    raw = @params["#{@prefix}#{key}"]
    return if raw.nil?
    unless raw.is_a?(String)
      @invalid = true
      return
    end
    raw.strip
  end

  def select(key, options)
    item = value(key)
    return if item.blank?
    if options.include?(item)
      @filters[key] = item
    else
      @invalid = true
    end
  end

  def number(key, prefix: nil)
    item = value(key)
    return if item.blank?
    item = item.delete_prefix(prefix) if prefix
    if /\A[1-9][0-9]{0,18}\z/.match?(item) && item.to_i <= ID_MAX
      @filters[key] = item.to_i
    else
      @invalid = true
    end
  end
end
