require_relative "mail_draft"
require_relative "native_mail_draft_deadline"

module BoardMove
  # Native messages can be one row per letter (SMF) or one per mailbox
  # (MyBB). Keep links only for incoming copies named by an actual draft.
  # The draft text stays out of these indexes.
  class NativeDraftLinks
    def initialize(db, engine, issue:)
      @engine = engine
      @drafts = MailDraft.adapter(db, engine)
      if engine == "smf20"
        require_relative "native_unsent_archive"
        @archive = NativeUnsentArchive.new(db, engine, issue: issue)
      elsif engine.start_with?("phpbb")
        require_relative "phpbb_draft_addresses"
        @archive = PhpbbDraftAddresses.new(db, engine, @drafts, issue: issue)
      elsif NativeMailDraftDeadline::ENGINES.include?(engine)
        @deadline = NativeMailDraftDeadline.new(db, engine, issue: issue)
      end
      @issue = issue
      @source = {}
      @destination = {}
      @seen = Set.new
    end

    def watch_replies(members, history: nil)
      return @archive.watch_replies(history, members) { |key| @source[key] = nil } if @archive
      return unless @drafts && %w[smf21 mybb18].include?(@engine)
      @deadline&.load(history)
      @drafts.read(members: members, issue: ->(*) {}) do |row|
        @source[[row["member"], row["reply"]]] = nil if row["reply"]
      end
    end

    def observe(row, kind, adapter)
      return if @source.empty?
      row.fetch("recipients").each do |copy|
        next unless copy["kept"]
        owner = copy["member"]
        id = @engine == "mybb18" ? adapter.received_copy_id(owner) : row["id"]
        key = [owner, id]
        next unless @source.key?(key)
        @source[key] = [kind, row["id"]]
        @archive&.capture_reply(row, id)
      end
    end

    def export(package, members, history: nil)
      return @archive.export(package, members, history) { |key| @source[key] } if @archive
      return unless @drafts
      @drafts.read(members: members, issue: @issue) do |row|
        MailDraft.validate!(row)
        next if @deadline && !@deadline.recover(row)
        if row["reply"]
          link = @source[[row["member"], row["reply"]]]
          if link
            row["reply_type"], row["reply"] = link
          else
            omit_link(row)
          end
        end
        package.add("mail_draft", **row)
      end
      @deadline&.finish
    end

    def prepare(row, required)
      MailDraft.validate!(row)
      raise Invalid, "Duplicate private draft" unless @seen.add?(row["id"])
      @has_deadline = true if @deadline && row["imported_until"]
      required.merge(row["to"]).merge(row["bcc"])
      return unless row["reply"]
      raise Invalid, "Missing private draft reply type" unless row["reply_type"]
      @destination[row.values_at("reply_type", "reply", "member")] = nil
    end

    def tracking_replies? = @destination.any?
    def deadline_metadata? = !!@has_deadline
    def deadline_approval_input = @deadline&.approval_input

    def delivered(row, id, original_member = nil, mapped: nil)
      return if @destination.empty?
      if original_member
        key = [row["type"], row["id"], original_member]
        @destination[key] = id if @destination.key?(key)
        return
      end
      row.fetch("recipients").each do |copy|
        next unless copy["kept"]
        key = [row["type"], row["id"], copy["member"]]
        next unless @destination.key?(key)
        @destination[key] = id
        @archive.capture_reply(mapped, id) if preserving?
      end
    end

    def write(row, accounts, history: nil)
      unless @drafts || preserving?
        @issue.call("mail_draft", row["id"], "Destination has no native private draft storage")
        return nil
      end
      if row["time"] > Time.now.to_i || row.fetch("imported_until", row["time"] + 180 * 86_400) <= Time.now.to_i
        @issue.call("mail_draft", row["id"], "Expired or future private draft omitted")
        return
      end
      if row["imported_until"] && row["imported_until"] > Time.now.to_i + 180 * 86_400
        raise Invalid, "Invalid imported expiry"
      end
      mapped = MailDraft.remap(row) do |member|
        raise Invalid, "Guest private draft participant" if accounts.guest?("author" => member)
        accounts.ids.fetch(member)
      end
      if row["reply"]
        id = @destination[row.values_at("reply_type", "reply", "member")]
        if id && (preserving? || %w[mybb18 smf21].include?(@engine))
          mapped["reply"] = id
        else
          omit_link(mapped)
        end
        mapped.delete("reply_type")
      end
      return @archive.save(mapped, history) if preserving?
      keep_deadline = @deadline && mapped["imported_until"] && BoardMove.preserve_drafts?
      raise Invalid, "Prepare history before preserving draft deadlines" if keep_deadline && !history&.prepared?
      return unless @drafts.write(mapped, issue: @issue) do |native_id, native_deadline|
        @deadline.save(mapped, native_id, native_deadline, history) if keep_deadline
      end
      if row["imported_until"] && @engine != "smf21" && !keep_deadline
        @issue.call("mail_draft", row["id"], "Native draft storage cannot enforce the RubyBoard deadline")
      end
      mapped["member"]
    end

    private

    def preserving? = @archive && BoardMove.preserve_drafts?

    def omit_link(row)
      row.delete("reply")
      @issue.call("mail_draft", row["id"], "No matching native reply link to a retained incoming copy")
    end
  end
end
