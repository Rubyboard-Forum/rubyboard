class Composition
  class Conflict < StandardError; end
  attr_reader :slow_mode_wait, :alt_text, :reply_to
  attr_reader :destination, :version, :key, :subject, :body, :markup, :poll_fields

  def initialize(member, destination, input = nil)
    @member = member
    @destination = destination
    if input
      @upload = input[:image]
      @alt_text = input[:alt_text] if input[:alt_text].is_a?(String)
      @markup = input.fetch(:markup, "markdown").to_s
      @key = input[:submission_key].to_s
      @version = input[:draft_version].to_s
      @subject = new_topic? ? input.fetch(:body_title, input[:title]).to_s : ""
      @body = input[:body].to_s.gsub(/\r\n?/, "\n")
    else
      saved = draft
      @markup = saved&.markup || "markdown"
      @key = saved&.submission_key || SecureRandom.uuid
      @version = saved&.version.to_s
      @subject = saved&.subject.to_s
      @body = saved&.body.to_s
    end
    @poll_fields = PollFields.new(input || saved || {}) if new_topic?
  end

  def queued? = @queued
  def photo? = @upload.present? || alt_text.present?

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

  def select_reply(id)
    return unless !new_topic? && Post.reply_links? && id.to_s.match?(/\A[1-9]\d{0,18}\z/)

    @reply_to = destination.posts.numbered.find_by(id: id)
  end

  def save!
    destination.with_lock do
      authorize_write!
      raise Conflict if receipt
      store!(current_draft!)
    end
  end

  def publish!
    @queued = false
    @slow_mode_wait = nil
    image = prepare_photo! if photo?

    destination.with_lock do
      authorize_write!(exclusive_forum: true)
      if (sent = receipt)
        next replay_post!(sent, image)
      end
      if (held = PostReview.find_by(member: @member, submission_key: key))
        raise Conflict if image || held.decision? || !held.matches?(self)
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

      settings = BoardSetting.current
      digest = PostingPolicy.check!(@member, body, settings, subject: subject, poll: poll_fields&.draft_attributes || {})
      if PostReview.pending.exists?(member: @member)
        raise PostingPolicy::Blocked, I18n.t("spam_members.pending_post")
      end
      texts = [body, subject, poll_fields&.question, poll_fields&.options]
      signal = SpamProtection.post_signal(@member, texts, digest)
      if @member.needs_first_post_review?(settings) || signal
        queue_for_review!(forum, saved, image, signal)
        next
      end

      post = create_post!
      image&.attach_to!(post)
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

  def prepare_photo!
    PostingPolicy.check_open!
    PostImage.prepare!(@member, @upload, alt_text)
  end

  def replay_post!(sent, image)
    raise Conflict unless sent.destination == destination
    previous = Post.visible_to(@member).find_by(id: sent.post_id)
    raise Conflict unless previous && previous.topic.forum_id == sent.source_forum_id
    raise Conflict unless previous.body == body && previous.markup == markup
    raise Conflict if previous.has_attribute?(:reply_to_id) && previous.reply_to_id != reply_to&.id
    raise Conflict if new_topic? && (previous.topic.title != subject.strip || !poll_fields.matches?(previous.topic))
    if image && !PostImage.exists?(post: previous, member: @member, alt_text: image.alt_text, jpeg: image.jpeg)
      raise Conflict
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

  def queue_for_review!(forum, saved, image, signal)
    if image
      raise SpamProtection::Blocked.new(signal, I18n.t("spam_members.photo_review")) if signal
      raise PostImage::Invalid, I18n.t("spam_members.first_photo_review")
    end
    PostReview.hold!(@member, forum, self, spam_signal: signal)
    SpamActivity.record!("post_review", signal) if signal
    saved&.destroy!
    @queued = true
  end

  def create_post!
    if new_topic?
      topic = destination.start_topic(@member, subject.strip, body, markup: markup)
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
      ForumWrite.check!(@member, destination.id, :create_topic)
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
    saved = draft
    raise Conflict unless version == saved&.version.to_s && (!saved || key == saved.submission_key)
    saved
  end

  def store!(saved)
    if body.blank? && subject.blank? && !poll_fields&.present?
      saved&.destroy!
      @version = ""
    else
      saved ||= Draft.new(member: @member, destination: destination, submission_key: key)
      saved.assign_attributes(poll_fields.draft_attributes) if new_topic?
      saved.update!(body: body, subject: subject, markup: markup, version: SecureRandom.hex(16))
      @version = saved.version
    end
  end
end
