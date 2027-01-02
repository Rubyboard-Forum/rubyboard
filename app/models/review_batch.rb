# The confirmation covers the exact submissions the moderator saw. Recheck
# the whole selection under a write transaction before recording any decision.
class ReviewBatch
  MAX = 25
  class Changed < StandardError; end

  attr_reader :reviews, :decision, :criteria

  def initialize(actor, ids, decision, lock: false, filters: {})
    @actor = actor
    @decision = decision
    raise Changed unless %w[approved declined].include?(decision)
    raise Changed unless ids.is_a?(Array) && (1..MAX).cover?(ids.length)
    raise Changed unless ids.all? { |id| id.is_a?(String) && id.match?(/\A[1-9]\d{0,17}\z/) }
    raise Changed unless ids.uniq.size == ids.size

    filters = Moderation::PendingFilters.new(actor, filters)
    @criteria = filters.criteria
    @reviews = filters.apply(PostReview.queue_for(actor)).where(id: ids).order(:id).lock(lock).preload(:member, :forum, :photo_headers).to_a
    raise Changed if reviews.length != ids.length
  end

  def token
    self.class.verifier.generate([reviews.map { |review| review.id.to_s }, decision, fingerprint, criteria],
      purpose: "review:#{@actor.id}", expires_in: 15.minutes)
  end

  def self.verifier = Rails.application.message_verifier("first-post-review")

  def self.commit!(actor, token, reason, filters: {})
    raise Changed unless token.is_a?(String) && token.bytesize <= 4096
    ids, decision, fingerprint, criteria = verifier.verified(token, purpose: "review:#{actor.id}")
    raise Changed unless ids
    PostReview.uncached do
      ForumAccess.with_request_cache do
        PostReview.transaction(requires_new: true) do
          batch = new(actor, ids, decision, lock: true, filters: filters)
          raise Changed unless batch.criteria == criteria && batch.fingerprint == fingerprint
          batch.reviews.each { |review| review.decide!(actor, decision, reason) }
          batch.reviews.size
        end
      end
    end
  end

  def fingerprint
    Digest::SHA256.hexdigest(reviews.map do |review|
      [review.id, review.member_id, review.member.name, review.forum_id, review.forum.name,
        review.topic_id, review.spam_signal, review.submission_key, review.payload,
        review.photo_headers.map { |photo| [photo.id, photo.alt_text, photo.byte_size] }]
    end.to_json)
  end
end
