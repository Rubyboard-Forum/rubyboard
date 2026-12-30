require "digest"
require "json"
require "set"
require_relative "mail_item"
require_relative "native_member_fingerprints"
require_relative "../board_transfer/source"

module BoardMove
  # Bind a protected file to the actual retained native letter. Raw hashes
  # include the persisted content and addresses, not mutable read/folder
  # flags. A deleted copy can shrink the audience but never add one.
  class NativeMailIdentity
    KEPT = 1
    BLIND = 2
    VIA_GROUP = 4
    BATCH = 250
    MAX_BYTES = 180 * 1024
    KEYS = %w[engine ids sender time sent recipients groups accounts group_identity content header portable].freeze
    DIGESTS = %w[accounts group_identity content header portable].freeze

    def initialize(db, engine)
      raise Invalid, "Unknown native mail profile" unless ENGINES.include?(engine)
      @db, @engine = db, engine
      @fingerprints = NativeMemberFingerprints.new(db, engine)
      @source = BoardTransfer::Source.new(db, engine)
      @columns = {}
      if mybb?
        require_relative "mybb_mail"
        @mybb = MybbMail.new(db, engine)
      end
    end

    # The compact recipient flags retain both historical addressing and the
    # independent audience. MyBB's original IDs are in increasing insert
    # order: the sent copy, if any, followed by every kept recipient.
    def self.validate!(binding)
      unless binding.is_a?(Hash) && binding.keys.all? { |key| key.is_a?(String) } && binding.keys.sort == KEYS.sort &&
          ENGINES.include?(binding["engine"]) &&
          DIGESTS.all? { |key| binding[key].is_a?(String) && /\A[0-9a-f]{64}\z/.match?(binding[key]) } &&
          binding["time"].is_a?(Integer) && binding["time"].between?(0, 4_294_967_295) &&
          [true, false].include?(binding["sent"])
        raise Invalid, "Invalid native mail binding"
      end
      engine, ids, sender, recipients, groups = binding.values_at("engine", "ids", "sender", "recipients", "groups")
      max_id = engine.start_with?("phpbb") ? 2**63 - 1 : 4_294_967_295
      valid_id = ->(id) { id.is_a?(Integer) && id.between?(1, max_id) }
      unless valid_id.call(sender) && ids.is_a?(Array) && ids.size.between?(1, MailItem::MAX_RECIPIENTS + 1) &&
          ids.all?(&valid_id) && ids == ids.uniq.sort && recipients.is_a?(Array) && recipients.size <= MailItem::MAX_RECIPIENTS &&
          groups.is_a?(Array) && groups.size <= MailItem::MAX_RECIPIENTS && (engine.start_with?("phpbb") || groups.empty?)
        raise Invalid, "Invalid native mail binding IDs"
      end
      unless groups.all? { |entry| entry.is_a?(Array) && entry.size == 2 && valid_id.call(entry[0]) && [0, 1].include?(entry[1]) } &&
          groups.map(&:first).uniq.size == groups.size && (groups.any? || recipients.any?) &&
          recipients.all? do |entry|
            entry.is_a?(Array) && entry.size == 2 && valid_id.call(entry[0]) && entry[1].is_a?(Integer) && entry[1].between?(0, 7) &&
              ((entry[1] & VIA_GROUP).zero? || entry[1] == (KEPT | BLIND | VIA_GROUP) && groups.any?)
          end
        raise Invalid, "Invalid native mail binding addresses"
      end
      copies = recipients.count { |_, flags| (flags & KEPT) != 0 } + (binding["sent"] ? 1 : 0)
      unless recipients.map(&:first).uniq.size == recipients.size && copies.positive? &&
          (engine != "mybb18" || recipients.any? { |_, flags| (flags & BLIND).zero? }) &&
          ids.size == (engine == "mybb18" ? copies : 1) && JSON.generate(binding).bytesize < MAX_BYTES
        raise Invalid, "Invalid native mail binding audience or size"
      end
      binding
    end

    def capture(mail, ids:, expected_subject: nil)
      MailItem.validate!(mail)
      return unless schema_valid? && valid_ids?(ids)
      people, addresses = recipients(mail), groups(mail)
      binding = {
        "engine" => @engine, "ids" => ids.sort, "sender" => mail.fetch("sender"), "time" => mail.fetch("time"),
        "sent" => mail.fetch("sent"), "recipients" => people, "groups" => addresses,
        "accounts" => account_identity(mail.fetch("sender"), people), "group_identity" => group_identity(addresses),
        "content" => "0" * 64, "header" => "0" * 64, "portable" => "0" * 64
      }
      self.class.validate!(binding)
      snapshot = state(binding, mail, ids.sort, capture: true)
      return unless snapshot
      if expected_subject
        expected = digest([mail["sender"], mail["time"], mail["body"], expected_subject])
        return unless snapshot.fetch("portable") == expected
      end
      binding.merge!(snapshot)
      self.class.validate!(binding)
    rescue Invalid, KeyError, TypeError, ArgumentError, JSON::GeneratorError
      nil
    end

    def matches?(binding, mail, ids:)
      self.class.validate!(binding)
      MailItem.validate!(mail)
      return false unless binding["engine"] == @engine && schema_valid? &&
        valid_ids?(ids) && ids.include?(mail["id"]) &&
        mail.values_at("sender", "time") == binding.values_at("sender", "time") &&
        groups(mail).sort == binding["groups"].sort && compatible_audience?(binding, mail)
      return false unless account_identity(binding["sender"], binding["recipients"]) == binding["accounts"] &&
        group_identity(binding["groups"]) == binding["group_identity"]
      snapshot = state(binding, mail, ids.sort, capture: false)
      !!snapshot && snapshot.all? { |key, value| binding[key] == value }
    rescue Invalid, KeyError, TypeError, ArgumentError, JSON::GeneratorError
      false
    end

    private

    def mybb? = @engine == "mybb18"
    def smf? = @engine.start_with?("smf")
    def digest(value) = Digest::SHA256.hexdigest(JSON.generate(value))
    def text_hash(text) = Digest::SHA256.hexdigest(text)
    def kept?(flags) = (flags & KEPT) != 0
    def blind?(flags) = (flags & BLIND) != 0
    def via_group?(flags) = (flags & VIA_GROUP) != 0
    def valid_ids?(ids)
      ids.is_a?(Array) && ids.size.between?(1, MailItem::MAX_RECIPIENTS + 1) &&
        ids.all? { |id| MailItem.id?(id) } && ids.uniq.size == ids.size
    end

    def recipients(mail)
      mail.fetch("recipients").map do |copy|
        flags = (copy.fetch("kept") ? KEPT : 0) | (copy.fetch("blind") ? BLIND : 0) | (copy["via_group"] ? VIA_GROUP : 0)
        [copy.fetch("member"), flags]
      end
    end

    def groups(mail)
      mail.fetch("groups", []).map do |group|
        raise Invalid, "Unbound native group address" if group["retired"] || !group.key?("id")
        [group.fetch("id"), group.fetch("blind") ? 1 : 0]
      end
    end

    def account_identity(sender, recipients)
      ids = ([sender] + recipients.map(&:first)).uniq.sort
      fingerprints = @fingerprints.fetch(ids)
      digest(ids.map { |id| [id, fingerprints.fetch(id)] }) if fingerprints.size == ids.size
    end

    def group_identity(groups)
      return digest([]) if groups.empty?
      return unless @engine.start_with?("phpbb") && has_columns?("groups", %w[group_id group_name group_type])
      ids = groups.map(&:first).sort
      rows = ids.each_slice(BATCH).flat_map do |page|
        @db.query("SELECT group_id,group_name,group_type FROM {prefix}groups WHERE group_id IN (#{page.join(',')}) ORDER BY group_id").rows
      end
      digest(rows) if rows.map(&:first) == ids
    end

    def compatible_audience?(binding, mail)
      return false if mail.fetch("sent") && !binding.fetch("sent")
      original = binding.fetch("recipients").to_h
      recipients(mail).all? do |id, flags|
        previous = original[id]
        previous && (previous & (BLIND | VIA_GROUP)) == (flags & (BLIND | VIA_GROUP)) &&
          (!kept?(flags) || kept?(previous))
      end
    end

    def audience(sender, sent, recipients)
      ids = recipients.filter_map { |id, flags| id if kept?(flags) }
      ids << sender if sent
      ids.tally
    end

    def state(binding, mail, ids, capture:)
      if mybb?
        mybb_state(binding, mail, ids, capture: capture)
      else
        return unless binding["ids"] == ids && ids.one?
        smf? ? smf_state(binding, mail, ids.first, capture: capture) : phpbb_state(binding, mail, ids.first, capture: capture)
      end
    end

    def portable_digest(table, key, id, subject, body, uid, mail, capture:)
      if capture
        fields = [subject, body, uid].compact.join(",")
        row = @db.query("SELECT #{fields} FROM {prefix}#{table} WHERE #{key}=#{id}").rows
        return unless row.one?
        raw_subject, raw_body, native_uid = row.first
        return unless [raw_subject, raw_body].all? { |text| text.is_a?(String) && text.valid_encoding? }
        plain = @source.method(:plain_text).call(raw_body, native_uid || "")
        plain = @mybb.decode_body(plain) if mybb?
        return unless plain == mail["body"]
        decoded = @source.method(:decode).call(raw_subject)
        digest([mail["sender"], mail["time"], plain, decoded])
      else
        digest(mail.values_at("sender", "time", "body", "subject"))
      end
    end

    def smf_state(binding, mail, id, capture:)
      rows = @db.query(<<~SQL).rows
        SELECT id_member_from,msgtime,deleted_by_sender,id_pm_head,SHA2(BINARY from_name,256),SHA2(BINARY subject,256),SHA2(BINARY body,256)
        FROM {prefix}personal_messages WHERE id_pm=#{id}
      SQL
      return unless rows.one?
      sender, time, removed, head, from_hash, subject_hash, body_hash = rows.first
      return unless sender == binding["sender"] && time == binding["time"] && [0, 1].include?(removed) &&
        [from_hash, subject_hash, body_hash].all? { |value| hash?(value) } && (removed == 0) == mail["sent"]
      original = binding["recipients"].to_h
      current = @db.query(<<~SQL).rows.filter_map do |member, bcc, deleted|
        SELECT id_member,bcc,deleted FROM {prefix}pm_recipients WHERE id_pm=#{id} ORDER BY id_member
      SQL
        return unless original.key?(member) && [0, 1].include?(bcc) && [0, 1].include?(deleted)
        flags = (bcc == 1 ? BLIND : 0) | (deleted == 0 ? KEPT : 0)
        return unless blind?(flags) == blind?(original[member]) && (!kept?(flags) || kept?(original[member]))
        [member, flags]
      end
      return unless current.map(&:first).uniq.size == current.size && current.sort == recipients(mail).sort
      return if capture && (current.sort != binding["recipients"].sort || mail["sent"] != binding["sent"])
      portable = portable_digest("personal_messages", "id_pm", id, "subject", "body", nil, mail, capture: capture)
      return unless portable
      { "content" => digest([sender, time, head, from_hash, subject_hash, body_hash]),
        "header" => digest(binding["recipients"].map { |member, flags| [member, flags & BLIND] }.sort), "portable" => portable }
    end

    def phpbb_state(binding, mail, id, capture:)
      rows = @db.query(<<~SQL).rows
        SELECT author_id,message_time,bbcode_uid,enable_bbcode,enable_smilies,enable_magic_url,enable_sig,
          SHA2(BINARY message_subject,256),SHA2(BINARY message_text,256),SHA2(BINARY to_address,256),SHA2(BINARY bcc_address,256)
        FROM {prefix}privmsgs WHERE msg_id=#{id}
      SQL
      return unless rows.one?
      row = rows.first
      return unless row.take(2) == binding.values_at("sender", "time") && row.last(4).all? { |value| hash?(value) }
      explicit = binding["recipients"].reject { |_, flags| via_group?(flags) }
      to, bcc = explicit.partition { |_, flags| !blind?(flags) }
      group_to, group_bcc = binding["groups"].partition { |_, blind| blind == 0 }
      expected_header = [phpbb_header(to, group_to), phpbb_header(bcc, group_bcc)].map { |header| text_hash(header) }
      return unless row.last(2) == expected_header
      actual = recipients(mail)
      # Explicit headers are immutable. Group deliveries have no separate
      # historical header entry and can disappear only on copy deletion.
      return unless actual.reject { |_, flags| via_group?(flags) }.map { |member, flags| [member, blind?(flags)] }.sort ==
        explicit.map { |member, flags| [member, blind?(flags)] }.sort
      return if actual.any? { |_, flags| via_group?(flags) && !kept?(flags) }
      return if capture && (actual.sort != binding["recipients"].sort || mail["sent"] != binding["sent"])
      participants = Set.new(binding["recipients"].map(&:first) + [binding["sender"]])
      current = @db.query(<<~SQL).rows.filter_map do |member, author, deleted, folder|
        SELECT user_id,author_id,pm_deleted,folder_id FROM {prefix}privmsgs_to WHERE msg_id=#{id}
      SQL
        return unless participants.include?(member) && author == binding["sender"] && [0, 1].include?(deleted) &&
          folder.is_a?(Integer) && folder >= -4
        member if deleted == 0 && ![-4, -3].include?(folder)
      end
      return unless current.tally == audience(binding["sender"], mail["sent"], actual)
      portable = portable_digest("privmsgs", "msg_id", id, "message_subject", "message_text", "bbcode_uid", mail, capture: capture)
      return unless portable
      { "content" => digest(row[0...-2]), "header" => digest(expected_header), "portable" => portable }
    end

    def phpbb_header(recipients, groups)
      (recipients.map { |member, _| "u_#{member}" } + groups.map { |id, _| "g_#{id}" }).join(":")
    end

    # MyBB has no envelope PK. The writer emits a sent row first and then
    # one received row for each retained recipient. Capture those exact IDs
    # and derive each row's distinct, privacy-preserving header from the
    # original addressing order. Verify every remaining row on return,
    # even if the native adapter has split or coalesced the apparent letter.
    def mybb_state(binding, mail, current_ids, capture:)
      source_ids = binding["ids"]
      sender = binding["sender"]
      to, bcc = binding["recipients"].partition { |_, flags| !blind?(flags) }.map { |entries| entries.map(&:first) }
      return if to.empty?
      public_header = MybbMail::AddressList.dump(to, [])
      public_hash = text_hash(public_header)
      blind_prefix = Digest::SHA256.new.update(public_header.sub(/\Aa:1:/, "a:2:").delete_suffix("}"))
      roles = []
      if binding["sent"]
        roles << [sender, true, to.one? ? to.first : 0, text_hash(MybbMail::AddressList.dump(to, bcc))]
      end
      binding["recipients"].each do |member, flags|
        next unless kept?(flags)
        header = if blind?(flags)
          blind_prefix.dup.update("s:3:\"bcc\";a:1:{i:0;i:#{member};}}").hexdigest
        else
          public_hash
        end
        roles << [member, false, member, header]
      end
      expected = source_ids.zip(roles).to_h
      received = []
      sent = false
      live = []
      content = nil
      rows = source_ids.each_slice(BATCH).flat_map do |page|
        @db.query(<<~SQL).rows
          SELECT pmid,uid,toid,fromid,folder,dateline,smilieoff,includesig,
            SHA2(BINARY subject,256),SHA2(BINARY message,256),SHA2(BINARY recipients,256)
          FROM {prefix}privatemessages WHERE pmid IN (#{page.join(',')}) ORDER BY pmid
        SQL
      end
      return if rows.empty? || rows.map(&:first).uniq.size != rows.size
      rows.each do |id, owner, toid, from, folder, time, smilieoff, includesig, subject_hash, body_hash, header_hash|
        member, is_sent, expected_toid, expected_header = expected.fetch(id)
        return unless owner == member && toid == expected_toid && from == sender && time == binding["time"] &&
          header_hash == expected_header && [subject_hash, body_hash].all? { |value| hash?(value) } && folder.is_a?(Integer) && folder.positive? && folder != 3
        record = digest([from, time, smilieoff, includesig, subject_hash, body_hash])
        return if content && content != record
        content = record
        next if folder == 4
        # A self-addressed message's two rows can have identical stored
        # headers. In that case the stock reader relies on Inbox/Sent to
        # establish their roles. Do not bind a row that changed its role.
        if owner == sender && toid == sender && to == [sender]
          return unless [1, 2].include?(folder) && (folder == 2) == is_sent
        end
        live << id
        is_sent ? sent = true : received << member
      end
      return unless live.sort == current_ids && sent == mail["sent"]
      return if capture && live != source_ids
      # MyBB received rows intentionally contain only their own blind
      # address. Losing the sent copy can remove other historical BCC rows
      # from the emitted header; that is an allowed audience reduction.
      visible_bcc = sent ? bcc : bcc & received
      expected_recipients = (to + visible_bcc).map do |member|
        [member, (visible_bcc.include?(member) ? BLIND : 0) | (received.include?(member) ? KEPT : 0)]
      end
      if capture
        # A deleted blind copy may have no surviving native header at all.
        return unless received.sort == recipients(mail).filter_map { |member, flags| member if kept?(flags) }.sort
      else
        return unless expected_recipients.sort == recipients(mail).sort
      end
      portable = portable_digest("privatemessages", "pmid", live.first, "subject", "message", nil, mail, capture: capture)
      return unless portable
      { "content" => content, "header" => digest(expected.to_a), "portable" => portable }
    end

    def hash?(value) = value.is_a?(String) && /\A[0-9a-f]{64}\z/.match?(value)

    def has_columns?(table, names)
      @columns[table] ||= @db.query(<<~SQL).rows.flatten
        SELECT column_name FROM information_schema.columns WHERE table_schema=DATABASE() AND table_name='{prefix}#{table}'
      SQL
      (names - @columns[table]).empty?
    end

    def unique_key?(table, column)
      @db.query(<<~SQL).rows.any?
        SELECT index_name FROM information_schema.statistics
        WHERE table_schema=DATABASE() AND table_name='{prefix}#{table}' AND non_unique=0
        GROUP BY index_name HAVING COUNT(*)=1 AND MAX(column_name)='#{column}' LIMIT 1
      SQL
    end

    def schema_valid?
      return @schema_valid if defined?(@schema_valid)
      @schema_valid = if mybb?
        has_columns?("privatemessages", %w[pmid uid toid fromid folder dateline smilieoff includesig subject message recipients]) &&
          has_columns?("users", %w[uid regdate username]) && unique_key?("privatemessages", "pmid") && unique_key?("users", "uid")
      elsif smf?
        has_columns?("personal_messages", %w[id_pm id_member_from msgtime deleted_by_sender id_pm_head from_name subject body]) &&
          has_columns?("pm_recipients", %w[id_pm id_member bcc deleted]) && has_columns?("members", %w[id_member date_registered member_name]) &&
          unique_key?("personal_messages", "id_pm") && unique_key?("members", "id_member")
      else
        has_columns?("privmsgs", %w[msg_id author_id message_time bbcode_uid enable_bbcode enable_smilies enable_magic_url enable_sig message_subject message_text to_address bcc_address]) &&
          has_columns?("privmsgs_to", %w[msg_id user_id author_id pm_deleted folder_id]) && has_columns?("users", %w[user_id user_regdate username]) &&
          unique_key?("privmsgs", "msg_id") && unique_key?("users", "user_id")
      end
    end
  end
end
