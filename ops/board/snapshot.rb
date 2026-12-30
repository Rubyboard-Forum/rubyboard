require_relative "instance"
require_relative "../snapshot_io"

module Board
  class Snapshot < SnapshotIO
    MAGIC = "RubyBoard production v1\n".b.freeze

    def initialize(instance)
      raise "Expected a production installation." unless instance.is_a?(Board::Instance)
      super
    end

    private

    def policy = { "environment" => "production" }

    def after_revoke(db)
      db.execute("DELETE FROM owner_setups") if db.table_info("owner_setups").any?
      # A historical registration policy may have allowed anyone to join.
      # Keep the cap and counters, and require the owner to reopen signups.
      if db.table_info("registration_settings").any?
        db.execute("UPDATE registration_settings SET mode = 'closed'")
      end
      # Restored permissions must be checked before announcing public URLs.
      if db.table_info("board_settings").any? { |column| column["name"] == "public_indexing" }
        db.execute("UPDATE board_settings SET public_indexing = 0")
      end
      return if db.table_info("alert_mails").empty?
      # A member may have unsubscribed after the snapshot. Never replay a
      # pending digest and require fresh consent while retaining bounce flags.
      db.execute(<<~SQL)
        UPDATE alert_mails SET frequency = 'off', nonce = lower(hex(randomblob(16))),
          due_at = NULL, failures = 0, batch_end = NULL, lease = NULL,
          through_id = COALESCE((SELECT MAX(id) FROM alerts WHERE member_id = alert_mails.member_id), 0)
      SQL
    end
  end
end
