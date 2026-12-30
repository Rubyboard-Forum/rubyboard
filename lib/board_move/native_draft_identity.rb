require_relative "native_mail_identity"

module BoardMove
  # The same identities protect complete SMF drafts and the address fields
  # missing from phpBB. No text or display names go in the reply index.
  class NativeDraftIdentity
    def initialize(db, engine)
      @people = NativeMemberFingerprints.new(db, engine)
      @mail = NativeMailIdentity.new(db, engine)
      @replies = {}
    end

    # Called only for a watched, retained incoming copy. The native body,
    # addressing and account identities are stable across reads and filing.
    # Sender deletion or another recipient's deletion need not sever a link.
    def capture_reply(mail, id)
      return if !mail || @replies.key?(id)
      binding = @mail.capture(mail, ids: [id])
      @replies[id] = if binding
        Digest::SHA256.hexdigest(JSON.generate(binding.values_at("engine", "ids", "content", "header", "accounts", "portable")))
      end
    end

    def reply(id) = @replies[id]

    def participants(row) = [row["member"], *row["to"], *row["bcc"]].uniq.sort

    def audience(row)
      ids = participants(row)
      fingerprints = @people.fetch(ids)
      return unless fingerprints.size == ids.size
      Digest::SHA256.hexdigest(JSON.generate([row.values_at("member", "to", "bcc"), fingerprints.sort]))
    end
  end
end
