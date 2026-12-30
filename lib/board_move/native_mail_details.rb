require_relative "native_mail_identity"
require_relative "native_mail_smileys"

module BoardMove
  # Parser identifiers, historical editor IDs and icons stay as inert
  # evidence. An explicitly restored smiley preference has its own verified
  # baseline alongside the original details.
  class NativeMailDetails
    KIND = "mail_details".freeze

    def self.unpack(row)
      data = row.fetch("data")
      unless row["kind"] == KIND && row["table"] == KIND && ENGINES.include?(row["engine"]) &&
          row["original"] == { "member" => row["member"] } && row.slice(*HistoryRecord::LINKS) == row["original"] &&
          HistoryRecord.timestamp?(row["expires"]) && row["expires"] > row["time"] &&
          [%w[baseline binding original], %w[baseline binding original smileys]].include?(data.keys.sort) &&
          (!data.key?("smileys") || data["smileys"] == true && (MailDetails::PHPBB + ["mybb18"]).include?(row["engine"])) &&
          data["baseline"].is_a?(String) && /\A[a-f0-9]{64}\z/.match?(data["baseline"]) &&
          data["binding"].is_a?(String) && data["binding"].bytesize < NativeMailIdentity::MAX_BYTES &&
          data["original"].is_a?(String) && data["original"].bytesize <= 8192
        raise Invalid, "Invalid protected mail details"
      end
      binding = NativeMailIdentity.validate!(JSON.parse(data["binding"], max_nesting: 6, allow_duplicate_key: false))
      unless binding.values_at("engine", "sender", "time") == row.values_at("engine", "member", "time") &&
          binding["ids"].first == row["id"]
        raise Invalid, "Mismatched protected mail details"
      end
      original = MailDetails.validate!(JSON.parse(data["original"], max_nesting: 3, allow_duplicate_key: false))
      if data.key?("smileys") && NativeMailSmileys.requested(original) != true
        raise Invalid, "Protected smiley setting has no exact original preference"
      end
      [binding, original]
    rescue JSON::ParserError
      raise Invalid, "Unreadable protected mail details"
    end

    attr_reader :unresolved

    def initialize(db, engine)
      @db, @engine, @sequences, @unresolved = db, engine, {}, 0
      # Keep the original auxiliary baseline format. NativeMailIdentity
      # already binds phpBB's UID and four switches, MyBB's smilieoff and
      # includesig, and SMF's from_name. Changing any of them invalidates
      # the letter binding, including on earlier protected installations.
      if engine == "mybb18"
        @table, @key, @columns = "privatemessages", "pmid", ["icon"]
      elsif MailDetails::PHPBB.include?(engine)
        @table, @key, @columns = "privmsgs", "msg_id", MailDetails::PHPBB_EDIT
      end
      if @table
        @columns &= @db.query("SELECT column_name FROM information_schema.columns WHERE table_schema=DATABASE() AND table_name='{prefix}#{@table}'").rows.flatten
      end
      @baseline = Digest::SHA256.hexdigest(JSON.generate([engine, @columns]))
    end

    def save(details, binding:, expires:, store:, restored_smileys: false)
      unless neutral?(binding["ids"]) && (!restored_smileys || smiley_state?(binding["ids"]))
        raise Invalid, "Unexpected native private letter metadata"
      end
      @origin ||= SecureRandom.hex(16)
      row = { "kind" => KIND, "table" => KIND, "id" => binding["ids"].first,
        "member" => binding["sender"], "time" => binding["time"], "expires" => expires,
        "data" => { "baseline" => @baseline, "binding" => JSON.generate(binding), "original" => JSON.generate(details) } }
      row["data"]["smileys"] = true if restored_smileys
      store.append(HistoryRecord.build(row, engine: @engine, origin: @origin))
    end

    def register(row, sequence)
      raise Invalid, "Mismatched private details profile" unless row["engine"] == @engine
      binding, = self.class.unpack(row)
      binding["ids"].each do |id|
        @sequences[id] = @sequences.key?(id) ? false : sequence
      end
      @unresolved += 1
    end

    def recover(reader, mail, ids:, cutoff:)
      return if !cutoff || cutoff <= Time.now.to_i
      sequence = @sequences[ids.first]
      return unless sequence && ids.all? { |id| @sequences[id] == sequence }
      row = reader.mail_details(sequence)
      return unless row["expires"] == cutoff && row.dig("data", "baseline") == @baseline
      binding, original = self.class.unpack(row)
      restored = row.dig("data", "smileys") == true
      return if mail.key?("details") && !restored
      return unless binding["ids"].all? { |id| @sequences[id] == sequence }
      @identity ||= NativeMailIdentity.new(@db, @engine)
      return unless @identity.matches?(binding, mail, ids: ids) && neutral?(ids)
      return unless !restored || smiley_state?(ids)
      binding["ids"].each { |id| @sequences.delete(id) }
      @unresolved -= 1
      original
    end

    private

    def smiley_state?(ids)
      @smileys ||= NativeMailSmileys.new(@db, @engine)
      @smileys.state(ids, enabled: true, receipt_neutral: false)
    end

    # A non-default or ambiguous native value wins, even if it is malformed
    # and thus was itself omitted. Check only the still-retained copies.
    def neutral?(ids)
      return true if !@table || @columns.empty?
      return false unless ids.any? && ids.all? { |id| MailItem.id?(id) }
      rows = @db.query("SELECT #{@columns.join(',')} FROM {prefix}#{@table} WHERE #{@key} IN (#{ids.join(',')})").rows
      defaults = @columns.map { |name| MailDetails::TEXT.include?(name) ? "" : 0 }
      rows.size == ids.size && rows.all? { |values| values == defaults }
    end
  end
end
