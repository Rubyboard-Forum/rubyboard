class PostAttachment < ApplicationRecord
  class ActiveFile < BoardMove::Invalid; end
  class InvalidDiscard < StandardError; end
  DISCARD_REASON_LIMIT = 400

  # Only the offline importer can create a file. Its name is a display label,
  # never a filesystem path. Readers get a download, never an embedded preview.
  belongs_to :post
  serialize :source_file, coder: JSON
  encrypts :source_file
  attr_readonly :source_file
  attr_readonly :post_id, :name, :byte_size, :sha256, :payload
  scope :released, -> { where.not(released_at: nil) }
  scope :held, -> { where(released_at: nil) }
  scope :metadata, -> { select(:id, :post_id, :name, :byte_size, :sha256, :released_at, :lock_version, :download_count) }
  scope :readable_by, ->(member) { released.where(post_id: Post.visible_to(member).select(:id)) }

  def self.hold!(post, name, bytes, download_count: 0, source_file: nil)
    raise BoardMove::Invalid, "Invalid attachment label" unless name.is_a?(String) && name.valid_encoding?
    label = name.split(/[\\\/]/).last.to_s.gsub(/[[:cntrl:]\u200e\u200f\u202a-\u202e\u2066-\u2069]/, "").strip
    label = "attachment.bin" if label.blank? || %w[. ..].include?(label)
    raise BoardMove::Invalid, "Attachment name too long" if label.bytesize > 1024
    raise BoardMove::Invalid, "Invalid attachment size" unless bytes.bytesize.between?(1, BoardMove::Package::MAX_ATTACHMENT)

    create!(post: post, name: label, byte_size: bytes.bytesize, sha256: Digest::SHA256.hexdigest(bytes), payload: bytes,
      download_count: download_count, source_file: source_file)
  end

  def self.for_page(posts)
    released.metadata.where(post_id: posts.map(&:id)).order(:id).group_by(&:post_id)
  end

  def verified_bytes
    unless payload.bytesize == byte_size && Digest::SHA256.hexdigest(payload) == sha256
      raise BoardMove::Invalid, "Stored file #{id} failed verification"
    end
    payload
  end

  def review_token(entry: post, policy: AttachmentReviewPolicy.new)
    decision_token(entry, policy, :review)
  end

  def discard_token(entry: post, policy: AttachmentReviewPolicy.new)
    decision_token(entry, policy, :discard)
  end

  def review!(actor, token:, release:)
    with_review(actor, token: token, purpose: :review, allow_removed: !release) do |owner, entry|
      raise ActiveRecord::StaleObjectError.new(self, "review") unless release == released_at.nil?
      if release && BoardMove::AttachmentSafety.active_file?(name, verified_bytes)
        raise ActiveFile, "Active or executable files must stay on hold. You can discard the file after review."
      end
      update!(released_at: release ? Time.current : nil)
      ModerationEvent.record!(actor: owner, action: release ? "release_attachment" : "hold_attachment",
        target: entry, forum: entry.topic.forum, reason: "Imported attachment ##{id}, SHA-256 #{sha256}")
    end
  end

  def discard!(actor, token:, reason:)
    with_review(actor, token: token, purpose: :discard, allow_removed: true) do |owner, entry|
      raise ActiveRecord::StaleObjectError.new(self, "discard") unless released_at.nil?
      reason = reason.strip if reason.is_a?(String)
      unless reason.is_a?(String) && reason.present? && reason.length <= DISCARD_REASON_LIMIT
        raise InvalidDiscard, "Enter a reason of 1 to #{DISCARD_REASON_LIMIT} characters for discarding this file."
      end

      ModerationEvent.record!(actor: owner, action: :discard_attachment, target: entry, forum: entry.topic.forum,
        reason: "Discarded held attachment ##{id}. #{reason}")
      destroy!
    end
  end

  private

  def decision_token(entry, policy, purpose)
    verifier.generate(review_state(entry, policy), purpose: purpose, expires_in: 30.minutes)
  end

  def verifier
    Rails.application.message_verifier(:attachment_review)
  end

  def review_state(entry, policy)
    context = Digest::SHA256.hexdigest(JSON.generate([PostRemoval.revision(entry), entry.member_id, entry.body,
      entry.markup, entry.topic.title, name, byte_size]))
    [id, lock_version, sha256, released_at.present?, context, policy.version(entry.topic.forum)]
  end

  def with_review(actor, token:, purpose:, allow_removed:)
    self.class.uncached do
      self.class.transaction(requires_new: true) do
        owner = Member.lock.find(actor.id)
        raise ForumWrite::Forbidden unless owner.staff? && owner.login_allowed?
        lock!
        posts = allow_removed ? Post.with_removed : Post.all
        entry = posts.lock.find(post_id)
        entry.topic = Topic.lock.find(entry.topic_id)
        expected = review_state(entry, AttachmentReviewPolicy.new)
        checked = verifier.verified(token.to_s, purpose: purpose)
        raise ActiveRecord::StaleObjectError.new(self, purpose.to_s) unless checked == expected

        yield owner, entry
      end
    end
  end
end
