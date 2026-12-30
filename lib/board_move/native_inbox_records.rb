require "securerandom"
require_relative "protected_inbox"
require_relative "native_member_fingerprints"

module BoardMove
  class NativeInboxRecords
    def initialize(db, engine, issue:)
      @db, @engine, @issue = db, engine, issue
      @people = NativeMemberFingerprints.new(db, engine)
    end

    def export(package, history, members:)
      # A prior archive is independent of the current native inbox. The
      # opt-in applies only to capturing new records on this installation.
      history.inbox_records.each_slice(32) do |batch|
        ids = batch.flat_map { |record| [record["member"], record.dig("data", "peer")] }.compact.uniq
        identities = @people.fetch(ids.select { |id| members.include?(id) })
        batch.each do |record|
          row = ProtectedInbox.unpack(record)
          data = record.fetch("data")
          unless identities[row["member"]] == data["owner"] &&
              (!row["peer"] || identities[row["peer"]] == data["target"])
            @issue.call("inbox_record", row["origin_id"], "Account changed or excluded. Private inbox record withheld")
            next
          end
          package.add("inbox_record", **row.except("type"))
        end
      end
      return 0 unless BoardMove.preserve_inbox_records?
      captured = 0
      catalog = SecureRandom.hex(16)
      adapter = InboxRecord.adapter(@engine).new(@db, @engine, issue: @issue)
      adapter.each(members: members) do |fields|
        row = fields.merge("engine" => @engine, "catalog" => catalog, "type" => "inbox_record",
          "kind" => @engine == "mybb18" ? "buddy_request" : "rule")
        InboxRecord.validate!(row)
        package.add("inbox_record", **row.except("type"))
        captured += 1
      end
      captured
    end

    def apply(package, history, accounts)
      return if package.counts["inbox_record"].zero?
      raise Invalid, "Prepare protected history for archived inbox settings" unless history.prepared?
      identities = @people.fetch(accounts.ids.values.uniq)
      package.each do |row|
        next unless row["type"] == "inbox_record"
        member = account(accounts, row.fetch("member"))
        peer = account(accounts, row["peer"]) if row["peer"]
        record = ProtectedInbox.build(row, engine: @engine, member: member, peer: peer,
          owner: identities.fetch(member), target: peer && identities.fetch(peer))
        history.save_inbox_record(record)
      end
      @issue.call("inbox_record", 0, "Original rules and requests retained privately. No filters or contacts activated")
    end

    private

    def account(accounts, id)
      if accounts.guest?("author" => id) || !accounts.ids.key?(id)
        raise Invalid, "Unknown or guest inbox participant"
      end
      accounts.ids.fetch(id)
    end
  end
end
