# Recheck membership inside the same transaction that changes the content.
# Neither a page rendered earlier nor the request's read cache grants a write.
class ForumWrite
  class Forbidden < StandardError; end

  def self.check!(member, forum_id, action, exclusive_forum: false, changing_ban: false)
    ActiveRecord::Base.uncached do
      ApplicationRecord.with_connection do |db|
        lock_policy!(db, member, forum_id, exclusive_forum: exclusive_forum, changing_ban: changing_ban)
      end
      permissions = ForumAccess.new(member)
      raise Forbidden unless permissions.signed_in?
      raise ActiveRecord::RecordNotFound unless permissions.allowed?(forum_id, :read)
      raise Forbidden unless permissions.allowed?(forum_id, action)

      permissions
    end
  end

  def self.lock_policy!(db, member, forum_id, exclusive_forum:, changing_ban:)
    return unless db.adapter_name == "PostgreSQL"
    raise ArgumentError, "Forum write authorization requires a transaction" unless db.transaction_open?

    # Take the tables together. A moderator may already hold a post lock,
    # so we can't wait indefinitely for a simultaneous permission change.
    TableLock.with_retry do
      db.execute("LOCK TABLE board_settings, forum_grants, memberships IN SHARE MODE NOWAIT")
      ban_lock = changing_ban ? "SHARE ROW EXCLUSIVE" : "SHARE"
      db.execute("LOCK TABLE forum_bans IN #{ban_lock} MODE NOWAIT")
    end

    Member.lock("FOR SHARE NOWAIT").where(id: member.id).pick(:id) if member&.persisted?

    mode = exclusive_forum ? "FOR UPDATE NOWAIT" : "FOR SHARE NOWAIT"
    visited = Set.new
    while forum_id && visited.add?(forum_id)
      forum_id = Forum.lock(mode).where(id: forum_id).pick(:parent_id)
      mode = "FOR SHARE NOWAIT"
    end
  end
  private_class_method :lock_policy!
end
