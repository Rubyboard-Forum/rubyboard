require "strscan"
require_relative "mybb_mail_folders"

module BoardMove
  # MyBB stores a separate row for every retained copy. There is deliberately
  # no inference of recipients' copies from the serialized addressing list.
  class MybbMail
    MAX_RECIPIENTS = 4096
    MAX_NATIVE_BYTES = 65_535
    MAX_GROUP_ROWS = MAX_RECIPIENTS * 2 + 1
    MAX_GROUP_METADATA = 16 * 1024 * 1024
    Copy = Struct.new(:id, :owner, :sent, :read, :to, :bcc, :label, :status, :read_at, :action_at, :receipt, :details, keyword_init: true)

    # Parse only the two literal array keys and bounded integer/string IDs
    # used by MyBB's own safe serializer. No object, reference, expression,
    # general-purpose deserialization, or PHP process is involved.
    class AddressList
      def self.parse(value, fallback:)
        return fallback_list(fallback) if value.nil? || value == "" || value == "a:0:{}"
        return unless value.is_a?(String) && value.ascii_only? && value.bytesize <= MAX_NATIVE_BYTES

        scanner = StringScanner.new(value)
        return unless scanner.scan(/a:([12]):\{/)
        count = scanner[1].to_i
        addresses = {}
        count.times do
          return unless scanner.scan(/s:(2|3):"(to|bcc)";/)
          key = scanner[2]
          return if scanner[1].to_i != key.bytesize || addresses.key?(key)
          ids = array(scanner)
          return unless ids
          addresses[key] = ids
        end
        return unless scanner.scan(/\}/) && scanner.eos?

        to = addresses.fetch("to", [])
        bcc = addresses.fetch("bcc", [])
        return if to.empty? || (to + bcc).uniq.size != to.size + bcc.size || to.size + bcc.size > MAX_RECIPIENTS

        [to.sort.freeze, bcc.sort.freeze]
      end

      def self.fallback_list(id)
        [[id].freeze, [].freeze] if id.is_a?(Integer) && id.positive?
      end

      def self.array(scanner)
        return unless scanner.scan(/a:(\d{1,4}):\{/)
        count = scanner[1].to_i
        return if count > MAX_RECIPIENTS
        ids = []
        count.times do |index|
          return unless scanner.scan(/i:(\d{1,4});/) && scanner[1].to_i == index
          if scanner.scan(/i:([0-9]{1,10});/)
            id = scanner[1].to_i
          elsif scanner.scan(/s:(\d{1,2}):"([0-9]{1,10})";/)
            return unless scanner[1].to_i == scanner[2].bytesize
            id = scanner[2].to_i
          else
            return
          end
          return unless id.between?(1, 4_294_967_295)
          ids << id
        end
        ids if scanner.scan(/\}/)
      end

      def self.dump(to, bcc)
        fields = { "to" => to }
        fields["bcc"] = bcc unless bcc.empty?
        pairs = fields.map do |key, ids|
          entries = ids.each_with_index.map { |id, index| "i:#{index};i:#{id};" }.join
          "s:#{key.bytesize}:\"#{key}\";a:#{ids.size}:{#{entries}}"
        end
        "a:#{fields.size}:{#{pairs.join}}"
      end
    end

    def initialize(db, engine)
      raise Invalid, "Unsupported MyBB mail profile" unless engine == "mybb18"
      @db = db
      @folders = MybbMailFolders.new(db, fits: ->(value) { fits_text?("pmfolders", value, table: "users") })
      @written_ids = []
    end

    attr_reader :written_ids, :current_ids
    attr_writer :copy_set

    def separate_drafts!
      @separate_drafts = true
    end

    def received_copy_id(owner)
      @current_received[owner]&.id
    end

    def read(members:, decode:, plain:, issue:, only_ids: nil)
      if only_ids && (!only_ids.is_a?(Array) || only_ids.empty? || only_ids.size > MailItem::MAX_RECIPIENTS + 1 || !only_ids.all? { |id| MailItem.id?(id) })
        raise Invalid, "Invalid native mail selection"
      end
      @capture_receipts = BoardMove.preserve_mail_receipts? && receipt_column?
      if BoardMove.preserve_mail_receipts? && !@capture_receipts
        issue.call("mail_receipt", 0, "Native MyBB receipt field unavailable")
      end
      envelope, copies = nil, []
      lists, metadata_bytes, independent = {}, 0, false
      output = ->(items) { emit_copies(envelope, items, members, decode, plain, issue) { |row| yield row } }
      each_native_row(only_ids) do |id, owner, toid, sender, folder, subject, body, time, status, serialized, read_at, action_at, receipt, *details|
        key = [sender, time, subject, body]
        if key != envelope
          output.call(copies) if envelope && copies.any?
          envelope, copies = key, []
          lists, metadata_bytes, independent = {}, 0, false
        end
        unless lists.key?(serialized)
          metadata_bytes += serialized.to_s.bytesize
          if !independent && metadata_bytes > MAX_GROUP_METADATA
            issue.call("message", id, "large MyBB envelope retained as independent copies")
            copies.each { |copy| output.call([copy]) }
            copies, lists, independent = [], {}, true
          end
          lists[serialized] = AddressList.parse(serialized, fallback: toid) unless independent || serialized.to_s.empty? || serialized == "a:0:{}"
        end
        addresses = lists.fetch(serialized) { AddressList.parse(serialized, fallback: toid) }
        copy = retained_copy(id, owner, toid, sender, folder, status, addresses, members, issue)
        next unless copy
        copy.details = details
        if @capture_receipts
          if [1, 2].include?(receipt) && !copy.sent
            copy.receipt = receipt
            if (receipt == 1 && copy.read) || (receipt == 2 && (!copy.read || !read_at.is_a?(Integer) || !time.is_a?(Integer) || !read_at.between?([1, time].max, Time.now.to_i)))
              issue.call("mail_receipt", id, "Inconsistent native receipt retained as historical status only")
            end
          elsif receipt != 0
            issue.call("mail_receipt", id, "Unsupported receipt value or sent-copy receipt omitted")
          end
        end
        if action_at && action_at != 0
          if [3, 4].include?(copy.status) && time.is_a?(Integer) && action_at.is_a?(Integer) && action_at.between?(time, Time.now.to_i)
            copy.action_at = action_at
          else
            issue.call("mail_copy", id, "Inconsistent MyBB reply or forward time omitted")
          end
        end
        if !copy.sent && read_at && read_at != 0
          if copy.read && time.is_a?(Integer) && read_at.is_a?(Integer) && read_at.between?(time, Time.now.to_i)
            copy.read_at = read_at
          else
            issue.call("mail_read_time", id, "Inconsistent MyBB read time omitted")
          end
        end

        if !independent && copies.size >= MAX_GROUP_ROWS
          issue.call("message", id, "large MyBB envelope retained as independent copies")
          copies.each { |previous| output.call([previous]) }
          copies, lists, independent = [], {}, true
        end
        independent ? output.call([copy]) : copies << copy
      end
      output.call(copies) if envelope && copies.any?
    end

    # The caller validates and maps all IDs and handles retention and counters.
    # Preflight the complete set of rows so a capacity failure never leaves a
    # partial message that the caller would count as fully retained.
    def write(row, subject:, issue:, archive: nil)
      @written_ids = []
      sender = row.fetch("sender")
      recipients = row.fetch("recipients")
      to = recipients.reject { |copy| copy.fetch("blind") }.map { |copy| copy.fetch("member") }
      bcc = recipients.select { |copy| copy.fetch("blind") }.map { |copy| copy.fetch("member") }
      if to.empty?
        return false if archive&.call(:blind)
        return omit(row, issue, "MyBB requires at least one visible To recipient")
      end
      return omit(row, issue, "MyBB recipient limit exceeded") if recipients.size > MAX_RECIPIENTS
      return omit(row, issue, "destination custom MyCode prevents safe plain message transfer") if custom_mycode?

      body = row.fetch("body")
      unless body.is_a?(String) && body.valid_encoding? && !body.delete("\r\n\t").match?(/[[:cntrl:]]/)
        return omit(row, issue, "body contains unrepresentable control text")
      end
      body = encode_body(body)
      unless fits_text?("message", body)
        return false if archive&.call(:body)
        return omit(row, issue, "body exceeds native text or character set limits")
      end
      fields = { fromid: sender, dateline: row.fetch("time"), subject: subject, message: body,
        smilieoff: 1, includesig: 0 }
      raise Invalid, "Unsupported native MyBB receipt storage" if receipt_storage && !receipt_column?
      fields[:receipt] = 0 if receipt_column?
      kept = recipients.select { |copy| copy.fetch("kept") }
      public_addresses = AddressList.dump(to, [])
      sent_addresses = AddressList.dump(to, bcc) if row.fetch("sent")
      largest_blind_id = kept.select { |copy| copy.fetch("blind") }.map { |copy| copy.fetch("member") }.max
      # All addressing strings contain only ASCII. The largest blind holder
      # ID produces the longest per-recipient encoding, so three checks are
      # sufficient before any inserts, even for thousands of copies.
      address_samples = [public_addresses, sent_addresses]
      address_samples << AddressList.dump(to, [largest_blind_id]) if largest_blind_id
      unless address_samples.compact.all? { |value| fits_text?("recipients", value) }
        return false if archive&.call(:addresses)
        return omit(row, issue, "recipient list exceeds native text limits")
      end
      sender_toid = to.one? ? to.first : 0
      sent_folder = destination_folder(row, sender, row["sent_labels"], default: 2, eligible: sender_toid != sender, issue: issue) if row.fetch("sent")
      # Resolve labels and verify transactional folder storage before any PM
      # row is inserted. Folder updates join the same native move transaction.
      placements = kept.map do |copy|
        member = copy.fetch("member")
        labels = copy["labels"]
        folder = if copy["inbox"] == false
          if labels.nil? || labels == []
            issue.call("message", row.fetch("id"), "MyBB requires a named custom folder for out-of-inbox placement; default placement retained")
          end
          destination_folder(row, member, labels, default: 1, eligible: member != sender || sender_toid != sender, issue: issue)
        else
          issue.call("message", row.fetch("id"), "MyBB cannot keep a custom folder label and inbox placement together; default placement retained") if labels && !labels.empty?
          1
        end
        [copy, folder, destination_status(row, copy, issue)]
      end
      if row.fetch("sent")
        status = ACTIONS.key(row.dig("sent_state", "action")) || 1
        stamp = action_timestamp(row["sent_state"], status)
        @written_ids << @db.insert("privatemessages", **fields, **stamp, uid: sender, toid: sender_toid,
          folder: sent_folder, status: status, recipients: sent_addresses)
      elsif recipients.any? { |copy| copy.fetch("blind") && !copy.fetch("kept") }
        issue.call("message", row.fetch("id"), "unowned BCC header addresses omitted from retained MyBB copies")
      end
      placements.each do |copy, folder, status|
        member = copy.fetch("member")
        # Never put other blind recipients on a received copy. MyBB's normal
        # interface may display BCC to an administrator reading their own PM.
        addresses = copy.fetch("blind") ? AddressList.dump(to, [member]) : public_addresses
        # No delivery receipt is requested or reactivated. A known time
        # belongs only to the received row, never the sender's copy.
        timestamp = copy["read_at"] && read_time_column? ? { readtime: copy["read_at"] } : {}
        timestamp.merge!(action_timestamp(copy["state"], status))
        id = @db.insert("privatemessages", **fields, **timestamp, uid: member, toid: member, folder: folder, status: status,
          recipients: addresses)
        @written_ids << id
        yield id, member if block_given?
      end
      @written_ids.freeze
      true
    end

    private

    def read_time_column? = time_columns.include?("readtime")
    def action_time_column? = time_columns.include?("statustime")
    def receipt_column? = %w[tinyint smallint mediumint int bigint].include?(receipt_storage)

    def receipt_storage
      return @receipt_storage if defined?(@receipt_storage)
      @receipt_storage = @db.query(<<~SQL).rows.dig(0, 0)
        SELECT DATA_TYPE FROM information_schema.columns WHERE table_schema=DATABASE()
        AND table_name='{prefix}privatemessages' AND column_name='receipt'
      SQL
    end

    public :read_time_column?, :action_time_column?, :receipt_column?

    def time_columns
      @time_columns ||= @db.query(<<~SQL).rows.flatten
        SELECT column_name FROM information_schema.columns WHERE table_schema=DATABASE()
        AND table_name='{prefix}privatemessages' AND column_name IN ('readtime','statustime')
        AND (data_type='bigint' OR (data_type='int' AND column_type LIKE '%unsigned%'))
      SQL
    end

    def detail_columns
      @detail_columns ||= MailDetails::MYBB_COLUMNS & @db.query(<<~SQL).rows.flatten
        SELECT column_name FROM information_schema.columns WHERE table_schema=DATABASE()
        AND table_name='{prefix}privatemessages'
      SQL
    end

    def each_native_row(only_ids)
      filters = []
      filters << "(folder<>3 OR folder IS NULL)" if @separate_drafts
      filters << "pmid IN (#{only_ids.join(',')})" if only_ids
      offset = 0
      loop do
        # Sort by exact content digests rather than MySQL's collation or
        # max_sort_length for TEXT values. The actual strings are compared too.
        rows = @db.query(<<~SQL).rows
          SELECT pmid,uid,toid,fromid,folder,subject,message,dateline,status,recipients,#{read_time_column? ? "readtime" : "NULL"},#{action_time_column? ? "statustime" : "NULL"},#{@capture_receipts ? "receipt" : "NULL"}#{",#{detail_columns.join(',')}" if detail_columns.any?}
          FROM {prefix}privatemessages #{"WHERE #{filters.join(' AND ')}" if filters.any?}
          ORDER BY fromid,dateline,SHA2(BINARY subject,256),SHA2(BINARY message,256),pmid LIMIT 250 OFFSET #{offset}
        SQL
        rows.each { |row| yield(*row) }
        break if rows.size < 250
        offset += rows.size
      end
    end

    def retained_copy(id, owner, toid, sender, folder, status, addresses, members, issue)
      reason = if folder == 3 || folder == 4
        "draft or deleted MyBB copy omitted"
      elsif !folder.is_a?(Integer) || folder < 1
        "unknown MyBB mail folder"
      elsif !members.include?(owner) || !members.include?(sender)
        "mail copy owner or sender excluded"
      elsif !toid.is_a?(Integer) || toid.negative?
        "invalid MyBB recipient identifier"
      elsif !addresses
        "invalid or unsupported MyBB recipient metadata"
      elsif !status.is_a?(Integer) || !status.between?(0, 4)
        "unknown MyBB read status"
      end
      if reason
        issue.call("message", id, reason)
        return
      end
      to, bcc = addresses
      recipients = to + bcc
      sent = if owner != sender
        false
      elsif toid == owner && recipients.include?(owner)
        # A self-addressed row in a custom folder loses its sent/inbox role.
        # With multiple public recipients or a blind self-address, the stock
        # sender row's toid is different, so this row is known to be received.
        if to != [owner]
          false
        elsif folder != 1 && folder != 2
          issue.call("message", id, "self-addressed MyBB copy has ambiguous folder role")
          return
        else
          folder == 2
        end
      else
        true
      end
      unless (sent && (toid.zero? || to.include?(toid))) || (!sent && toid == owner && recipients.include?(owner))
        issue.call("message", id, "MyBB copy ownership conflicts with addressing metadata")
        return
      end
      label = @folders.label(owner, folder, issue: issue, id: id) if folder >= 5
      if (sent && folder == 1) || (!sent && folder == 2)
        issue.call("message", id, "MyBB copy moved into another standard folder; default portable placement retained")
      end
      if status == 2
        issue.call("message", id, "MyBB legacy read status has no additional portable state")
      end
      Copy.new(id: id, owner: owner, sent: sent, read: status.positive?, to: to, bcc: bcc, label: label, status: status)
    end

    def emit_copies(envelope, copies, members, decode, plain, issue)
      # Same-second sends can share the body, subject (including a native
      # fallback) and To list. Preserve authenticated copy boundaries before
      # inferring an envelope. Never add addresses or copies from history.
      sender, time = envelope
      groups = copies.group_by { |copy| [copy.to, @copy_set&.call(copy.id, sender, time)] }
      groups.each_value do |group|
        if compatible?(group)
          emit(envelope, group, members, decode, plain, issue) { |row| yield row }
        else
          issue.call("message", group.first.id, "ambiguous identical MyBB sends retained as independent copies")
          group.each { |copy| emit(envelope, [copy], members, decode, plain, issue) { |row| yield row } }
        end
      end
    end

    def compatible?(group)
      sent, received = group.partition(&:sent)
      return false if sent.size > 1 || received.map(&:owner).uniq.size != received.size
      return false if group.first.to.size + group.flat_map(&:bcc).uniq.size > MAX_RECIPIENTS
      # Native source copies normally contain identical BCC lists. Safe
      # destination copies contain only the blind holder's own address.
      # Accept those subsets, but never combine contradictory full lists.
      authoritative = sent.map(&:bcc) + received.reject { |copy| copy.bcc.empty? || copy.bcc == [copy.owner] }.map(&:bcc)
      return false if authoritative.uniq.size > 1
      return true if authoritative.empty?

      group.all? { |copy| (copy.bcc - authoritative.first).empty? }
    end

    def emit(envelope, group, members, decode, plain, issue)
      sender, time, raw_subject, raw_body = envelope
      sent_copy = group.find(&:sent)
      sent = !!sent_copy
      received = group.reject(&:sent).to_h { |copy| [copy.owner, copy] }
      to = group.first.to
      bcc = group.flat_map(&:bcc).uniq.sort
      id = sent && to.one? && bcc.empty? && received.size == 1 ? received.values.first.id : group.map(&:id).min
      addresses = to.map { |member| [member, false] } + bcc.map { |member| [member, true] }
      if addresses.size > MAX_RECIPIENTS || (to & bcc).any?
        issue.call("message", id, "conflicting MyBB recipient lists omitted")
        return
      end
      valid = addresses.select { |member, _| members.include?(member) }
      issue.call("message", id, "unmapped MyBB recipients omitted from addressing metadata") if valid.size != addresses.size
      if valid.empty?
        issue.call("message", id, "no mapped MyBB recipient remains")
        return
      end
      recipients = valid.map do |member, blind|
        copy = received[member]
        entry = { "member" => member, "blind" => blind, "kept" => !!copy, "read" => !!copy&.read }
        if copy
          entry["read_at"] = copy.read_at if copy.read_at
          entry["state"] = action_state(copy) if copy.action_at
          (entry["state"] ||= {})["receipt"] = copy.receipt if copy.receipt
          if copy.label
            entry["labels"] = [copy.label]
            entry["inbox"] = false
          end
          entry["replied"] = true if copy.status == 3
          entry["forwarded"] = true if copy.status == 4
        end
        entry
      end
      return unless sent || recipients.any? { |copy| copy["kept"] }

      unless raw_body.is_a?(String) && raw_body.valid_encoding?
        issue.call("message", id, "invalid MyBB body omitted")
        return
      end
      body = decode_body(plain.call(raw_body, ""))
      unless body.is_a?(String) && body.valid_encoding? && !body.strip.empty? && body.length <= 100_000 && !body.include?("\0")
        issue.call("message", id, "empty or unrepresentable MyBB body omitted")
        return
      end
      row = { "id" => id, "sender" => sender, "sent" => sent, "recipients" => recipients, "time" => time, "body" => body }
      if detail_columns.any?
        # Keep only values shared by every retained copy. One mailbox
        # owner cannot supply a different owner's missing parser choices.
        fields = {}
        detail_columns.each_with_index do |name, index|
          values = group.map { |copy| copy.details[index] }.uniq
          fields[name] = values.first if values.size == 1
        end
        if fields.size != detail_columns.size
          issue.call("mail_details", id, "Inconsistent private letter details omitted")
        end
        MailDetails.capture!(row, "mybb18", fields, issue: issue)
      end
      row["sent_labels"] = [sent_copy.label] if sent_copy&.label
      row["sent_state"] = action_state(sent_copy) if sent_copy && ACTIONS.key?(sent_copy.status)
      if raw_subject.is_a?(String) && raw_subject.valid_encoding?
        row["subject"] = decode.call(raw_subject)
      elsif raw_subject
        issue.call("message_subject", id, "invalid MyBB subject omitted")
      end
      @current_received = received
      @current_ids = group.map(&:id).sort.freeze
      begin
        yield row
      ensure
        @current_received = @current_ids = nil
      end
    end

    def destination_folder(row, owner, labels, default:, eligible:, issue:)
      return default if labels.nil? || labels == []
      unless labels.is_a?(Array) && labels.one?
        issue.call("message", row.fetch("id"), "MyBB supports one native folder per copy; default placement retained")
        return default
      end
      unless eligible
        issue.call("message", row.fetch("id"), "MyBB custom placement would obscure the role of a self-addressed copy; default placement retained")
        return default
      end
      @folders.assign(owner, labels.first, issue: issue, id: row.fetch("id")) || default
    end

    # MyBB stores only the most recent action of this row's owner.
    # statustime is neither a read time nor a request for a receipt.
    ACTIONS = { 3 => "replied", 4 => "forwarded" }.freeze

    def action_state(copy)
      { "action" => ACTIONS.fetch(copy.status), "action_at" => copy.action_at }.compact
    end

    def action_timestamp(state, status)
      return {} unless state && state["action_at"] && ACTIONS[status] == state["action"] && action_time_column?
      { statustime: state["action_at"] }
    end

    def destination_status(row, copy, issue)
      id = row.fetch("id")
      if copy["forwarded_message"]
        issue.call("message", id, "MyBB cannot mark a received message as forwarded by its sender")
      end
      replied = copy["replied"] == true
      forwarded = copy["forwarded"] == true
      if !copy.fetch("read")
        issue.call("message", id, "MyBB reply or forward status cannot be combined with unread state") if replied || forwarded
        return 0
      end
      if replied && forwarded
        if (latest = ACTIONS.key(copy.dig("state", "action")))
          issue.call("message", id, "MyBB can show only the most recent recorded action")
          return latest
        end
        issue.call("message", id, "MyBB has one latest reply or forward status; both markers omitted")
        return 1
      end
      return 3 if replied
      return 4 if forwarded
      1
    end

    def encode_body(text)
      # MyBB preserves decimal entities even with HTML disabled. Escaping
      # delimiters before its display-time parser keeps markup, URL schemes,
      # bare URLs, and literal entity strings as text. No external fetch runs.
      # MyBB replaces ;) even at the end of a decimal entity followed
      # by a closing parenthesis. Keep :) intact and encode any closing
      # parentheses that would otherwise turn punctuation into a wink.
      escaped = text.gsub(/[&<>\[\]\/@.\r]|:(?!\))/) { |character| "&##{character.ord};" }
      escaped.gsub(/&#\d+;\)+/) { |match| match.gsub(")", "&#41;") }
    end

    def decode_body(text)
      return text unless text.is_a?(String) && text.valid_encoding?
      text.gsub(/&#([0-9]{1,7});/) do |encoded|
        scalar = Regexp.last_match(1).to_i
        scalar.between?(1, 0x10ffff) && !scalar.between?(0xd800, 0xdfff) ? [scalar].pack("U") : encoded
      end
    end
    public :decode_body

    def custom_mycode?
      return @custom_mycode if defined?(@custom_mycode)
      @custom_mycode = @db.table_names.include?("mycode") && @db.query("SELECT 1 FROM {prefix}mycode WHERE active=1 LIMIT 1").rows.any?
    end

    def fits_text?(field, value, table: "privatemessages")
      @columns ||= {}
      length, bytes, charset = @columns[[table, field]] ||= @db.query("SELECT CHARACTER_MAXIMUM_LENGTH, CHARACTER_OCTET_LENGTH, CHARACTER_SET_NAME FROM information_schema.columns WHERE table_schema=DATABASE() AND table_name='{prefix}#{table}' AND column_name='#{field}'").rows.first
      return false unless length && bytes && charset
      return false if value.length > length.to_i
      byte_limit = [bytes.to_i, MAX_NATIVE_BYTES].min
      return value.bytesize <= byte_limit if charset == "utf8mb4"
      return value.bytesize <= byte_limit && value.codepoints.all? { |point| point <= 0xffff } if %w[utf8 utf8mb3].include?(charset)
      return false unless charset.match?(/\A[a-zA-Z0-9_]+\z/)

      encoded_size, converted = @db.query("SELECT OCTET_LENGTH(CONVERT(CONVERT(X'#{value.unpack1('H*')}' USING utf8mb4) USING #{charset})), CONVERT(CONVERT(CONVERT(X'#{value.unpack1('H*')}' USING utf8mb4) USING #{charset}) USING utf8mb4)").rows.first
      converted == value && encoded_size <= byte_limit
    end

    def omit(row, issue, reason)
      issue.call("message", row.fetch("id"), "#{reason}; omitted")
      false
    end
  end
end
