require "digest"
require "json"
require_relative "native_member_fingerprints"
require_relative "mail_draft"

module BoardMove
  # SMF 2.1 and MyBB keep the editable native draft. Only an authenticated
  # cutoff and two digests are retained, never a second copy of the writing
  # or addresses. The cutoff must outlive routine pruning to prevent an
  # expired, still-editable native row from reappearing on a later move.
  class NativeMailDraftDeadline
    KIND = "mail_draft_deadline".freeze
    TABLE = "mail_draft_deadlines".freeze
    ENGINES = %w[smf21 mybb18].freeze

    def self.validate!(row)
      data = row.fetch("data")
      unless ENGINES.include?(row["engine"]) && row["table"] == TABLE &&
          row["original"] == { "member" => row["member"] } && row.slice(*HistoryRecord::LINKS) == row["original"] &&
          HistoryRecord.id?(row["member"]) && !row.key?("expires") && data.keys.sort == %w[cutoff draft owner] &&
          MailDraft.timestamp?(data["cutoff"]) && data["cutoff"] > row["time"] &&
          %w[draft owner].all? { |key| data[key].is_a?(String) && /\A[a-f0-9]{64}\z/.match?(data[key]) }
        raise Invalid, "Invalid protected private draft deadline"
      end
    end

    def initialize(db, engine, issue:)
      @db, @engine, @issue = db, engine, issue
      @people = NativeMemberFingerprints.new(db, engine)
      @pending = Hash.new { |hash, key| hash[key] = [] }
      @now = Time.now.to_i
      @decisions = Digest::SHA256.new
      @recorded = false
    end

    def save(mapped, native_id, native_deadline, history)
      owner, time = mapped.values_at("member", "time")
      cutoff = [mapped.fetch("imported_until"), native_deadline].compact.min
      account = @people.fetch([owner])[owner]
      draft = fingerprint(native_id, owner, time)
      unless account && draft && cutoff > time
        raise Invalid, "Cannot verify the native private draft deadline"
      end
      history.save_mail_draft_deadline(id: native_id, owner: owner, time: time, cutoff: cutoff,
        account: account, draft: draft)
      @decisions.update(JSON.generate([mapped.fetch("id"), time, cutoff]))
      @recorded = true
      @issue.call("mail_draft", mapped.fetch("id"), "Draft deadline retained for protected return; review native editor retention separately")
    end

    def approval_input
      @decisions.hexdigest if @recorded
    end

    def load(history)
      history&.mail_draft_deadlines&.each do |row|
        @pending[row.fetch("id")] << row
      end
    end

    def recover(row)
      id, member, time = row.values_at("id", "member", "time")
      records = @pending.delete(id)
      return true unless records
      eligible = records.select { |record| record.values_at("member", "time") == [member, time] }
      account = @people.fetch([member])[member] unless eligible.empty?
      draft = fingerprint(id, member, time) if account
      matches = eligible.select do |record|
        account && draft && record.dig("data", "owner") == account && record.dig("data", "draft") == draft
      end
      if matches.empty?
        @issue.call("mail_draft", id, "Native draft or owner changed; earlier deadline not attached to a different draft")
        return true
      end
      cutoff = ([row["imported_until"]] + matches.map { |record| record.dig("data", "cutoff") }).compact.min
      if cutoff <= @now || time > @now
        @issue.call("mail_draft", id, "Expired or future private draft omitted")
        return false
      end
      row["imported_until"] = cutoff
      true
    end

    def finish
      @pending.each_key { |id| @issue.call("mail_draft", id, "Native draft unavailable; earlier deadline withheld") }
      @pending.clear
    end

    private

    def fingerprint(id, owner, time)
      return unless MailDraft.id?(id) && MailDraft.id?(owner) && MailDraft.timestamp?(time)
      if @engine == "smf21"
        rows = @db.query(<<~SQL).rows
          SELECT id_member,poster_time,id_reply,SHA2(BINARY subject,256),SHA2(BINARY body,256),SHA2(BINARY to_list,256)
          FROM {prefix}user_drafts WHERE id_draft=#{id} AND type=1 AND id_board=0 AND id_topic=0 LIMIT 2
        SQL
      else
        # deletetime is the editable reply pointer on a MyBB draft. Older
        # reduced fixtures omit the column, so bind the absent state too.
        unless defined?(@mybb_reply_field)
          present = @db.query(<<~SQL).rows.any?
            SELECT 1 FROM information_schema.columns WHERE table_schema=DATABASE()
            AND table_name='{prefix}privatemessages' AND column_name='deletetime'
          SQL
          @mybb_reply_field = present ? "deletetime" : "'absent'"
        end
        rows = @db.query(<<~SQL).rows
          SELECT uid,dateline,fromid,toid,folder,status,receipt,includesig,smilieoff,#{@mybb_reply_field},
            SHA2(BINARY subject,256),SHA2(BINARY message,256),SHA2(BINARY recipients,256)
          FROM {prefix}privatemessages WHERE pmid=#{id} AND folder=3 AND uid=fromid LIMIT 2
        SQL
      end
      return unless rows.one? && !rows.first.any?(&:nil?) && rows.first.take(2) == [owner, time]
      Digest::SHA256.hexdigest(JSON.generate([@engine, id, *rows.first]))
    end
  end
end
