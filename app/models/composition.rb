class Composition
  class Conflict < StandardError; end
  MAX_QUOTES = 8
  attr_reader :slow_mode_wait, :reply_to, :photos, :photos_expired, :selection_changed
  attr_reader :destination, :version, :key, :subject, :body, :markup, :poll_fields, :topic_prefix_id

  def initialize(member, destination, input = nil)
    @member = member
    @destination = destination
    @photos = CompositionPhotos.new(member, input || {})
    if input
      @quote_ids = input.fetch(:quote_ids, [])
      @markup = input.fetch(:markup, "markdown").to_s
      @key = input[:submission_key].to_s
      @version = input[:draft_version].to_s
      @subject = new_topic? ? input.fetch(:body_title, input[:title]).to_s : ""
      @body = input[:body].to_s.gsub(/\r\n?/, "\n")
    else
      saved = @saved = draft
      @markup = saved&.markup || "markdown"
      @key = saved&.submission_key || SecureRandom.uuid
      @version = saved&.version.to_s
      @subject = saved&.subject.to_s
      context = saved&.reply_context || {}
      stale = saved&.stale_photos?
      @photos_expired = stale || context["photos_expired"]
      @body = stale ? saved.body_without_photos : saved&.body.to_s
      @quote_ids = context.fetch("quote_ids", [])
      @selection_changed = true if context["reply_to_id"] && !select_reply(context["reply_to_id"])
    end
    if new_topic?
      @topic_prefix_id = (input ? input[:topic_prefix_id] : context["topic_prefix_id"]).to_s.presence
      @poll_fields = PollFields.new(input || saved || {})
    end
  end

  def queued? = @queued
  def alt_text = photos.alt_text
  def photo? = photos.requested?

  def saved_photos
    return [] unless saved?
    saved = @saved || draft
    return [] unless saved && key == saved.submission_key && version == saved.version
    photos.for_editor(saved)
  end

  # Keep IDs only. Going to the next page must not bring back a removed
  # post, or a quote moved to a forum the reader cannot enter.
  def selected_quotes
    return [] unless valid_quote_ids? && @quote_ids.any? && !new_topic?
    available = destination.posts.numbered.includes(:member).where(id: @quote_ids).index_by(&:id)
    quotes = @quote_ids.filter_map { |id| available[id.to_i] }
    @selection_changed = true if quotes.size != @quote_ids.size
    quotes
  end

  def new_topic? = destination.is_a?(Forum)
  def saved? = version.present?

  def self.quote(post)
    author = I18n.t("ui.quote_author", name: post.member.name)
    text = PostMarkup.excerpt(post.body, post.markup, **post.rendering_options).first(1200)
    "> #{author}\n" + text.lines.map { |line| "> #{line}" }.join + "\n\n"
  end

  def append_quote(post)
    separator = if body.empty? || body.end_with?("\n\n")
      ""
    elsif body.end_with?("\n")
      "\n"
    else
      "\n\n"
    end
    with_quote = body + separator + self.class.quote(post)
    return false if with_quote.length > 10_000

    @body = with_quote
    true
  end

  def finish_selection!(insert:)
    if insert
      original = body
      selected_quotes.each do |post|
        next if append_quote(post)
        @body = original
        raise PostingPolicy::Blocked, I18n.t("editor.js.quote_limit")
      end
    end
    @quote_ids = []
  end

  def select_reply(id)
    return unless !new_topic? && Post.reply_links? && id.to_s.match?(/\A[1-9]\d{0,18}\z/)

    @reply_to = destination.posts.numbered.find_by(id: id)
  end

  def save!
    photos.prepare!(draft: true)
    destination.with_lock do
      authorize_write!
      raise Conflict if receipt
      check_reply_target!
      store!(current_draft!)
    end
  end

  def publish!
    @queued = false
    @slow_mode_wait = nil
    photos.prepare!(draft: false)

    destination.with_lock do
      authorize_write!(exclusive_forum: true)
      if (sent = receipt)
        next replay_post!(sent)
      end
      if (held = PostReview.find_by(member: @member, submission_key: key))
        raise Conflict if held.decision? || !held.matches?(self) || !photos.matches_review?(held)
        @queued = true
        next
      end

      check_reply_target!
      saved = current_draft!
      if !new_topic? && destination.locked?
        store!(saved)
        next
      end

      # Hold the forum lock from the cooldown check through post creation.
      forum = new_topic? ? destination : Forum.lock.find(destination.forum_id)
      next if defer_for_slow_mode!(forum, saved)

      raise PostingPolicy::Blocked, I18n.t("draft_photos.use_quotes") unless @quote_ids == []
      photos.apply!(saved, forum.id, publishing: true)
      @body = photos.remove_placements(body, markup)
      settings = BoardSetting.current
      digest = PostingPolicy.check!(@member, body, settings, subject: subject, poll: poll_fields&.draft_attributes || {})
      if PostReview.pending.exists?(member: @member)
        raise PostingPolicy::Blocked, I18n.t("spam_members.pending_post")
      end
      texts = [body, subject, poll_fields&.question, poll_fields&.options]
      signal = SpamProtection.post_signal(@member, texts, digest)
      if @member.needs_first_post_review?(settings) || signal
        queue_for_review!(forum, saved, signal)
        next
      end

      post = create_post!
      photos.publish_to!(post, saved)
      Submission.create!(member: @member, submission_key: key, destination: destination,
        source_forum_id: forum.id, post_id: post.id, body_digest: digest)
      saved&.destroy!
      post
    end
  rescue SpamProtection::Blocked => error
    SpamActivity.record!("image_post", error.signal)
    raise
  end

  private

  def replay_post!(sent)
    raise Conflict unless sent.destination == destination
    previous = Post.visible_to(@member).find_by(id: sent.post_id)
    raise Conflict unless previous && previous.topic.forum_id == sent.source_forum_id
    raise Conflict unless previous.markup == markup && photos.matches_post?(previous, body)
    raise Conflict if previous.has_attribute?(:reply_to_id) && previous.reply_to_id != reply_to&.id
    raise Conflict if new_topic? && (previous.topic.title != subject.strip || !poll_fields.matches?(previous.topic))
    if new_topic? && TopicLabel.table_exists?
      raise Conflict unless TopicLabel.where(topic_id: previous.topic_id).pick(:topic_prefix_id).to_s == topic_prefix_id.to_s
    end
    previous
  end

  def check_reply_target!
    return unless reply_to && !destination.posts.exists?(reply_to.id)

    @reply_to = nil
    raise PostingPolicy::Blocked, I18n.t("post_replies.unavailable")
  end

  def defer_for_slow_mode!(forum, saved)
    wait = Forum.uncached { forum.posting_wait(@member) }
    return false unless wait.positive?

    @slow_mode_wait = wait
    store!(saved)
    true
  end

  def queue_for_review!(forum, saved, signal)
    if photos.attached? && signal
      raise SpamProtection::Blocked.new(signal, I18n.t("spam_members.photo_review"))
    end
    review = PostReview.hold!(@member, forum, self, spam_signal: signal)
    photos.queue_for!(review, saved)
    SpamActivity.record!("post_review", signal) if signal
    saved&.destroy!
    @queued = true
  end

  def create_post!
    if new_topic?
      topic = destination.start_topic(@member, subject.strip, body, markup: markup)
      TopicLabel.create!(topic: topic, topic_prefix: @prefix) if @prefix
      poll_fields.publish!(topic, @member)
      topic.posts.first
    else
      destination.posts.create!(member: @member, body: body, markup: markup) do |reply|
        reply.reply_to = reply_to if reply_to
      end
    end
  end

  def authorize_write!(exclusive_forum: false)
    if new_topic?
      access = ForumWrite.check!(@member, destination.id, :create_topic)
      @prefix = TopicPrefix.choice!(destination, topic_prefix_id, access) if topic_prefix_id
    else
      ForumWrite.check!(@member, destination.forum_id, :reply, exclusive_forum: exclusive_forum)
      raise ActiveRecord::RecordNotFound unless Topic.visible_to(@member).exists?(destination.id)
    end
  end

  def receipt
    raise Conflict unless key.match?(/\A[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}\z/)
    Submission.find_by(member: @member, submission_key: key)
  end

  def draft
    Draft.working.find_by(member: @member, destination: destination)
  end

  def current_draft!
    saved = Draft.working.lock.find_by(member: @member, destination: destination)
    raise Conflict unless version == saved&.version.to_s && (!saved || key == saved.submission_key)
    saved
  end

  def valid_quote_ids?
    @quote_ids.is_a?(Array) && @quote_ids.length <= MAX_QUOTES && @quote_ids.uniq.size == @quote_ids.size &&
      @quote_ids.all? { |id| id.is_a?(String) && id.match?(/\A[1-9]\d{0,18}\z/) && id.to_i < 2**63 }
  end

  def store!(saved)
    unless valid_quote_ids? && (@quote_ids.empty? || (!new_topic? && destination.posts.where(id: @quote_ids).count == @quote_ids.size))
      raise PostingPolicy::Blocked, I18n.t("draft_photos.selection_changed")
    end
    photos.apply!(saved, new_topic? ? destination.id : destination.forum_id, publishing: false)
    @body = photos.remove_placements(body, markup)
    if body.blank? && subject.blank? && !poll_fields&.present? && !reply_to && @quote_ids.empty? && !photos.attached?
      saved&.destroy!
      @version = ""
    else
      saved ||= Draft.new(member: @member, destination: destination, submission_key: key)
      saved.assign_attributes(poll_fields.draft_attributes) if new_topic?
      context = { reply_to_id: reply_to&.id, quote_ids: @quote_ids.presence, topic_prefix_id: topic_prefix_id }.compact
      saved.update!(body: body, subject: subject, markup: markup, version: SecureRandom.hex(16), reply_context: context.presence)
      photos.save_to!(saved)
      @version = saved.version
      saved
    end
  end
end
