class Moderation::PendingFilters
  SIGNALS = %w[domain phrase word_rule links repeat].freeze
  attr_reader :forum, :filter, :signal

  def initialize(actor, params)
    @forum = Moderation::QueueForumFilter.new(params[:forum_id], forum_ids: ForumAccess.for(actor).ids_for(:moderate))
    @filter = %w[flagged first].include?(params[:filter]) ? params[:filter] : nil
    raw = params[:signal]
    unless raw.nil? || raw == ""
      @signal = SIGNALS.include?(raw) ? raw : "unavailable"
      @filter ||= "flagged"
    end
  end

  def invalid?
    forum.invalid? || (signal && (!SIGNALS.include?(signal) || filter != "flagged"))
  end

  def specified? = forum.specified? || signal.present?

  def forum_scope(scope)
    invalid? ? scope.none : forum.apply(scope)
  end

  def apply(scope)
    scope = forum_scope(scope)
    scope = scope.where.not(spam_signal: nil) if filter == "flagged"
    scope = scope.where(spam_signal: nil) if filter == "first"
    scope = scope.where(spam_signal: signal) if signal
    scope
  end

  def params
    forum.params.merge({ filter: filter, signal: signal }.compact)
  end

  def criteria = [forum.value, filter, signal]
end
