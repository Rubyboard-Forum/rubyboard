# Compare the actual effective guest policy before and after a proposed
# permission or branch change, while the caller still owns the write lock.
class GuestAccessChange
  attr_reader :changes

  def initialize
    @before = ForumAccess.new(nil)
  end

  def compare!
    after = ForumAccess.new(nil)
    @changes = Forum.order(:id).filter_map do |forum|
      before_rights = ForumAccess::GUEST_DEFAULT.select { |right| @before.allowed?(forum, right) }
      after_rights = ForumAccess::GUEST_DEFAULT.select { |right| after.allowed?(forum, right) }
      next if before_rights == after_rights

      { forum: forum, before: before_rights, after: after_rights }
    end
  end

  # A signed digest ties the owner's confirmation to both the proposed edit
  # and its effective audience. Recompute it during the write transaction.
  def confirmation(actor:, context:, submitted:, required: false)
    expands_access = changes.any? { |change| (change[:after] - change[:before]).any? }
    return unless required || expands_access || submitted.present?

    details = changes.map { |change| [change[:forum].id, change[:forum].name, change[:before], change[:after]] }
    signature = Digest::SHA256.hexdigest([context, details].to_json)
    verifier = Rails.application.message_verifier("public-forum-access")
    purpose = "owner:#{actor.id}"
    return if submitted.is_a?(String) && submitted.bytesize <= 4096 &&
      verifier.verified(submitted, purpose: purpose) == signature

    verifier.generate(signature, purpose: purpose, expires_in: 15.minutes)
  end
end
