# An owner can clear an unused starter forum. A database cascade must
# never remove a member's draft, subscription, saved search or history.
class UnusedSection
  DEPENDENCIES = [
    ForumArtwork, ForumBan, ForumGrant, ForumMute, ForumRule, ForumWatch, ImportedHistory,
    ModerationEvent, MoveCheckpoint, PostReview, Report, SavedSearch
  ].freeze

  def initialize(record)
    @record = record
  end

  def blocker
    if @record.is_a?(Category)
      return :forums if @record.forums.exists?
      return :linked if MoveCheckpoint.exists?(category_id: @record.id)
    else
      return :children if @record.children.exists?
      return :topics if @record.topics.exists?
      return :linked if linked_forum?
    end
    return :linked if imported?
  end

  def confirmation(actor)
    verifier.generate(revision, purpose: purpose(actor), expires_in: 15.minutes)
  end

  def remove(actor:, name:, token:)
    @record.with_lock do
      raise ForumWrite::Forbidden unless ForumAccess.new(actor).owner?
      next :changed unless token.is_a?(String) && token.bytesize <= 4096 &&
        verifier.verified(token, purpose: purpose(actor)) == revision
      next :name unless name == @record.name

      reason = blocker
      next reason if reason

      @record.destroy!
      nil
    end
  rescue ActiveRecord::InvalidForeignKey
    :linked
  end

  private

  def linked_forum?
    id = @record.id
    DEPENDENCIES.any? { |model| model.unscoped.exists?(forum_id: id) } ||
      Draft.exists?(destination: @record) || Submission.exists?(destination: @record) ||
      Submission.exists?(source_forum_id: id) || ImportedAccessRecord.exists?(local_forum_id: id) ||
      ModerationEvent.exists?(related_forum_id: id) ||
      ModerationEvent.exists?(target_type: "Forum", target_id: id)
  end

  def imported?
    match = { kind: @record.model_name.singular, local_id: @record.id }
    ImportReference.exists?(match) || LegacyAlias.exists?(match)
  end

  def verifier = Rails.application.message_verifier("unused-board-section")
  def purpose(actor) = "#{actor.id}:#{@record.model_name.singular}:#{@record.id}"
  def revision = Digest::SHA256.hexdigest(@record.attributes.sort.to_json)
end
