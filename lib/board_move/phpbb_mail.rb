require "cgi"
require_relative "phpbb_mail_folders"

module BoardMove
  # phpBB stores one message plus independently retained mailbox rows. The
  # address headers describe visibility; they cannot establish retained access.
  class PhpbbMail
    include PhpbbMailFolders
    SENT = [-2, -1].freeze
    WITHHELD = [-4, -3].freeze
    INBOX = 0
    MAX_ID = 2**63 - 1
    FLAGS = { "replied" => "pm_replied", "forwarded_message" => "pm_forwarded" }.freeze

    attr_reader :file_messages

    attr_reader :current_head

    def thread_column? = columns("privmsgs").include?("root_level")

    def initialize(db, engine)
      @file_messages = {}
      @db, @engine, @columns, @text_columns = db, engine, {}, {}
    end

    def read(members:, decode:, plain:, issue:, only_ids: nil)
      if only_ids && (!only_ids.is_a?(Array) || only_ids.empty? || only_ids.size > MailItem::MAX_RECIPIENTS + 1 || !only_ids.all? { |id| MailItem.id?(id) })
        raise Invalid, "Invalid native mail selection"
      end
      return enum_for(__method__, members: members, decode: decode, plain: plain, issue: issue, only_ids: only_ids) unless block_given?

      last = 0
      # bbcode_uid is already selected for reading the body.
      metadata = (MailDetails::PHPBB_EDIT + MailDetails::PHPBB_SWITCHES) & columns("privmsgs")
      flags = (FLAGS.values + ["pm_marked"]) & columns("privmsgs_to")
      copy_fields = %w[msg_id user_id author_id folder_id pm_deleted pm_unread] + flags
      loop do
        messages = @db.query(<<~SQL).rows
          SELECT msg_id,author_id,message_time,message_text,bbcode_uid,message_subject,to_address,bcc_address,message_attachment,#{thread_column? ? "root_level" : "0"}#{",#{metadata.join(',')}" if metadata.any?}
          FROM {prefix}privmsgs WHERE msg_id>#{last} #{"AND msg_id IN (#{only_ids.join(',')})" if only_ids} ORDER BY msg_id LIMIT 100
        SQL
        break if messages.empty?
        ids = messages.map { |row| Integer(row.first) }
        copies = @db.query(<<~SQL).rows.map { |values| copy_fields.zip(values).to_h }.group_by { |copy| copy.fetch("msg_id") }
          SELECT #{copy_fields.join(',')}
          FROM {prefix}privmsgs_to WHERE msg_id IN (#{ids.join(',')}) ORDER BY msg_id,user_id,folder_id
        SQL
        folders = custom_folders(copies.values.flatten(1))
        messages.each do |message|
          @current_head = message[9]
          row = read_message(message, copies.fetch(message.first, []), folders, members, decode, plain, issue)
          next unless row
          fields = metadata.zip(message.drop(10)).to_h
          fields["bbcode_uid"] = message[4]
          MailDetails.capture!(row, @engine, fields, issue: issue)
          yield row
        end
        last = ids.last
      end
    end

    def important_column? = columns("privmsgs_to").include?("pm_marked")

    def write(row, subject:, issue:, archive: nil)
      id = row.fetch("id")
      sender = row.fetch("sender")
      recipients = row.fetch("recipients")
      groups = row.fetch("groups", [])
      unless native_id?(sender) && recipients.all? { |copy| native_id?(copy.fetch("member")) } &&
          recipients.map { |copy| copy.fetch("member") }.uniq.size == recipients.size &&
          groups.all? { |group| group_id?(group["id"]) && [true, false].include?(group["blind"]) } &&
          groups.map { |group| group.fetch("id") }.uniq.size == groups.size &&
          (recipients.any? || groups.any?) && (row.fetch("sent") || recipients.any? { |copy| copy.fetch("kept") }) &&
          recipients.all? { |copy| !copy["via_group"] || (copy["via_group"] == true && groups.any? && copy["blind"] && copy["kept"]) }
        return omitted(issue, id, "invalid or unrepresentable phpBB mail participants")
      end
      group_ids = groups.map { |group| group.fetch("id") }
      unless existing_group_ids(group_ids).sort == group_ids.sort
        return omitted(issue, id, "destination mail group unavailable; group visibility cannot be preserved")
      end
      # A lone read inbox row to oneself has the same native representation
      # as a sent copy moved into the inbox. Avoid creating that ambiguity.
      self_copy = recipients.find { |copy| copy.fetch("member") == sender }
      if !row.fetch("sent") && self_copy && self_copy.fetch("kept") && self_copy.fetch("read")
        return false if archive&.call(:self_copy)
        return omitted(issue, id, "read self-addressed copy cannot be distinguished from moved sent mail")
      end

      text = CGI.escapeHTML(row.fetch("body"))
      if %w[phpbb32 phpbb33].include?(@engine)
        return omitted(issue, id, "message contains unsupported XML control characters") if text.match?(/[\x00-\x08\x0b\x0c\x0e-\x1f]/)
        text = "<t>#{text.gsub("\n", "<br/>\n")}</t>"
      end
      unless representable_text?(text, "privmsgs", "message_text")
        return false if archive&.call(:body)
        return omitted(issue, id, "message body cannot be represented on this destination")
      end

      # Only explicitly addressed people are written as u_ID. Actual group
      # deliveries retain a mailbox row, never an expanded address header.
      explicit = recipients.reject { |copy| copy["via_group"] }
      to, bcc = explicit.partition { |copy| !copy.fetch("blind") }
      group_to, group_bcc = groups.partition { |group| !group.fetch("blind") }
      msg_id = @db.insert("privmsgs", author_id: sender, message_time: Integer(row.fetch("time")),
        message_subject: subject, message_text: text, to_address: header(to, group_to), bcc_address: header(bcc, group_bcc),
        enable_bbcode: 0, enable_smilies: 0, enable_magic_url: 0, enable_sig: 0)
      if row.fetch("sent")
        labels = row.fetch("sent_labels", [])
        if labels.any? && (self_copy || groups.any?)
          issue.call("mail_folder", id, "sent labels omitted because a moved sent copy would be ambiguous with self or group delivery")
          labels = []
        end
        folder = write_folder(sender, labels, -1, id, issue)
        add_copy(msg_id, sender, sender, folder: folder, unread: false, flags: important_flag(row["sent_state"]))
      end
      recipients.each do |copy|
        next unless copy.fetch("kept")
        member = copy.fetch("member")
        labels = copy.fetch("labels", [])
        if labels.any? && copy.fetch("inbox", true)
          issue.call("mail_folder", id, "phpBB cannot retain both inbox placement and custom labels; inbox retained")
          labels = []
        end
        folder = write_folder(member, labels, INBOX, id, issue)
        flags = recipient_flags(copy, id, issue).merge(important_flag(copy["state"]))
        add_copy(msg_id, sender, member, folder: folder, unread: !copy.fetch("read"), flags: flags)
      end
      yield msg_id if block_given?
      true
    end

    private

    def read_message(message, copies, folders, members, decode, plain, issue)
      id, sender, time, body, uid, subject, raw_to, raw_bcc, attachment = message
      return omit_read(issue, id, "source sender is unavailable") unless members.include?(sender) && native_id?(sender)

      parsed = parse_addresses(raw_to, raw_bcc)
      return omit_read(issue, id, "malformed addresses cannot establish recipient visibility") unless parsed
      addresses, all_groups = parsed
      excluded = addresses.reject { |member, _| members.include?(member) && native_id?(member) }
      issue.call("mail_recipient", id, "addressed account unavailable; recipient metadata omitted") if excluded.any?
      addresses = addresses.except(*excluded.keys)
      groups = all_groups.slice(*existing_group_ids(all_groups.keys))
      group_delivery = groups.any? && groups.size == all_groups.size
      if groups.size != all_groups.size
        issue.call("mail_recipient", id, "unknown group header omitted; non-explicit delivery cannot be verified")
      end
      return omit_read(issue, id, "no mapped individual or verified group addresses") if addresses.empty? && groups.empty?

      # A deleted/withheld row cannot grant access. A withheld row can still
      # identify the recipient role of a self-addressed message. The group
      # header is evidence of addressing, never a membership-based grant.
      retained = copies.filter_map do |copy|
        member, author, folder, deleted, unread = copy.values_at("user_id", "author_id", "folder_id", "pm_deleted", "pm_unread")
        next if deleted == 1
        unless deleted == 0 && author == sender && [0, 1].include?(unread) && valid_folder?(member, folder, folders)
          issue.call("mail_copy", id, "malformed or orphaned mailbox row omitted")
          next
        end
        unless native_id?(member) && members.include?(member) && (member == sender || addresses.key?(member) || group_delivery)
          issue.call("mail_copy", id, "mailbox owner unavailable or missing from verified addresses; copy omitted")
          next
        end
        if WITHHELD.include?(folder)
          issue.call("mail_copy", id, "held or undelivered recipient copy omitted")
        elsif folder == -2
          issue.call("mail_folder", id, "outbox placement normalised to sent mail")
        end
        { member: member, folder: folder, unread: unread == 1, source: copy }
      end.group_by { |copy| copy.fetch(:member) }

      sender_copies = retained.fetch(sender, [])
      if addresses.key?(sender) || all_groups.any?
        # Group delivery can include the sender, independently of current
        # group membership. A lone read non-sent row is therefore ambiguous.
        own = self_addressed_copies(sender_copies)
        issue.call("mail_copy", id, "ambiguous self-addressed or group sender mailbox copies omitted") unless own
        sent_copy, self_recipient = own || [nil, nil]
      else
        sent_copy = sender_copy(sender_copies, id, issue)
      end

      recipients = addresses.map do |member, blind|
        copy = member == sender ? self_recipient : recipient_copy(retained.fetch(member, []), id, issue)
        recipient(member, blind, copy, folders, decode, id, issue)
      end
      if group_delivery
        (retained.keys - addresses.keys).each do |member|
          copy = member == sender ? self_recipient : recipient_copy(retained.fetch(member, []), id, issue)
          next unless copy && !WITHHELD.include?(copy.fetch(:folder))
          recipients << recipient(member, true, copy, folders, decode, id, issue).merge("via_group" => true)
        end
      end
      return omit_read(issue, id, "no accessible retained sender or recipient copy") unless sent_copy || recipients.any? { |copy| copy["kept"] }

      return omit_read(issue, id, "invalid message body") unless body.is_a?(String) && body.valid_encoding?
      text = plain.call(body, uid)
      return omit_read(issue, id, "empty or invalid message body") unless text.is_a?(String) && text.valid_encoding? && !text.strip.empty?
      row = { "id" => id, "sender" => sender, "sent" => !!sent_copy, "recipients" => recipients, "time" => time, "body" => text }
      row["groups"] = groups.map { |group, blind| { "id" => group, "blind" => blind } } if groups.any?
      if sent_copy
        row["sent_state"] = { "important" => true } if important?(sent_copy, id, issue)
        label = folder_label(sent_copy, folders, decode, id, issue)
        row["sent_labels"] = [label] if label
      end
      if subject.is_a?(String) && subject.valid_encoding?
        row["subject"] = decode.call(subject)
      elsif subject
        issue.call("message_subject", id, "invalid subject omitted")
      end
      @file_messages[id] = sender if attachment == 1
      row
    end

    def recipient(member, blind, copy, folders, decode, id, issue)
      kept = copy && !WITHHELD.include?(copy.fetch(:folder))
      result = { "member" => member, "blind" => blind, "kept" => !!kept, "read" => !!(kept && !copy.fetch(:unread)) }
      return result unless kept
      result["state"] = { "important" => true } if important?(copy, id, issue)
      label = folder_label(copy, folders, decode, id, issue)
      if label
        result["labels"] = [label]
        result["inbox"] = false
      end
      FLAGS.each do |field, native|
        next unless copy.fetch(:source).key?(native)
        value = copy.fetch(:source)[native]
        if value == 1
          result[field] = true
        elsif value != 0
          issue.call("mail_copy", id, "invalid mailbox status flag omitted")
        end
      end
      result
    end

    def parse_addresses(raw_to, raw_bcc)
      users, groups = {}, {}
      [[raw_to, false], [raw_bcc, true]].each do |raw, blind|
        return unless raw.is_a?(String) && raw.valid_encoding?
        next if raw.empty?
        raw.split(":", -1).each do |token|
          match = /\A([ug])_([1-9]\d{0,18})\z/.match(token)
          return unless match
          id = Integer(match[2])
          addresses = match[1] == "u" ? users : groups
          return if id > MAX_ID || addresses.key?(id)
          addresses[id] = blind
        end
      end
      [users, groups] if users.any? || groups.any?
    end

    def existing_group_ids(ids)
      return [] if ids.empty? || !columns("groups").include?("group_id")
      @db.query("SELECT group_id FROM {prefix}groups WHERE group_id IN (#{ids.join(',')})").rows.flatten.tally.filter_map do |id, count|
        id if count == 1
      end
    end

    def columns(table)
      @columns[table] ||= if @db.table_names.include?(table)
        @db.query("SELECT COLUMN_NAME FROM information_schema.columns WHERE TABLE_SCHEMA=DATABASE() AND TABLE_NAME='{prefix}#{table}'").rows.flatten
      else
        []
      end
    end

    def custom_folders(copies)
      ids = copies.filter_map { |row| row["folder_id"] if row["folder_id"].is_a?(Integer) && row["folder_id"].positive? }.uniq
      return {} if ids.empty? || (%w[folder_id user_id] - columns("privmsgs_folder")).any?
      name = columns("privmsgs_folder").include?("folder_name") ? "folder_name" : "NULL"
      @db.query("SELECT folder_id,user_id,#{name} FROM {prefix}privmsgs_folder WHERE folder_id IN (#{ids.join(',')})").rows.group_by(&:first).filter_map do |id, rows|
        [id, { member: rows.first[1], name: rows.first[2] }] if rows.one?
      end.to_h
    end

    def valid_folder?(member, folder, folders)
      folder.is_a?(Integer) && (folder.between?(-4, INBOX) || (folder.positive? && folders.dig(folder, :member) == member))
    end

    def folder_label(copy, folders, decode, id, issue)
      folder = copy.fetch(:folder)
      return unless folder.positive?
      raw = folders.dig(folder, :name)
      if raw.is_a?(String) && raw.valid_encoding?
        label = decode.call(raw)
        return label.strip if valid_label?(label, trim: true)
      end
      issue.call("mail_folder", id, "invalid or unrepresentable private folder label omitted")
      nil
    end

    def valid_label?(label, trim: false)
      return false unless label.is_a?(String) && label.valid_encoding? && !label.match?(/[[:cntrl:]]/)
      trimmed = label.strip
      trimmed.length.between?(1, 100) && trimmed.match?(/[^[:space:]]/) && (trim || trimmed == label)
    end

    def sender_copy(copies, id, issue)
      if copies.size == 1 && !WITHHELD.include?(copies.first.fetch(:folder)) && !copies.first.fetch(:unread)
        copies.first
      else
        issue.call("mail_copy", id, "ambiguous sender mailbox copy omitted") if copies.any?
        nil
      end
    end

    def recipient_copy(copies, id, issue)
      return copies.first if copies.size == 1 && !SENT.include?(copies.first.fetch(:folder))
      issue.call("mail_copy", id, "ambiguous recipient mailbox copy omitted") if copies.any?
      nil
    end

    def self_addressed_copies(copies)
      return [nil, nil] if copies.empty?
      return if copies.size > 2
      senders, remaining = copies.partition { |copy| SENT.include?(copy.fetch(:folder)) }
      if senders.one? && !senders.first.fetch(:unread)
        return [senders.first, remaining.first] if remaining.size <= 1
      elsif senders.empty?
        # An unread or not-yet-delivered row originates in the recipient
        # mailbox. A read row outside Sentbox could be a moved sent copy.
        receivers, other = remaining.partition { |copy| copy.fetch(:unread) || WITHHELD.include?(copy.fetch(:folder)) }
        return [other.first, receivers.first] if receivers.one? && other.size <= 1
      end
      nil
    end

    def native_id?(value) = value.is_a?(Integer) && value.between?(2, MAX_ID)
    def group_id?(value) = value.is_a?(Integer) && value.between?(1, MAX_ID)

    def header(copies, groups)
      (copies.map { |copy| "u_#{copy.fetch('member')}" } + groups.map { |group| "g_#{group.fetch('id')}" }).join(":")
    end

    # phpBB marks the individual privmsgs_to row as important, including
    # sent folders. This is unrelated to forum reports or read receipts.
    def important?(copy, id, issue)
      raw = copy.fetch(:source)
      return false unless raw.key?("pm_marked")
      unless [0, 1].include?(raw["pm_marked"])
        issue.call("mail_copy", id, "Invalid important mark omitted")
      end
      raw["pm_marked"] == 1
    end

    def important_flag(state)
      state && state["important"] && important_column? ? { pm_marked: 1 } : {}
    end

    def recipient_flags(copy, id, issue)
      issue.call("mail_copy", id, "recipient-forwarded action has no matching phpBB native status") if copy["forwarded"]
      FLAGS.filter_map do |field, native|
        next unless copy[field] == true
        if columns("privmsgs_to").include?(native)
          [native, 1]
        else
          issue.call("mail_copy", id, "destination mailbox status flag unavailable")
          nil
        end
      end.to_h
    end

    def write_folder(member, labels, fallback, id, issue)
      return fallback if labels.empty?
      unless labels.one? && valid_label?(labels.first)
        issue.call("mail_folder", id, "multiple or invalid private labels cannot be represented in one phpBB folder")
        return fallback
      end
      name = CGI.escapeHTML(labels.first)
      unless writable_folders? && representable_text?(name, "privmsgs_folder", "folder_name")
        issue.call("mail_folder", id, "destination private folder storage unavailable or label unrepresentable")
        return fallback
      end
      rows = @db.query(<<~SQL).rows
        SELECT folder_id FROM {prefix}privmsgs_folder WHERE user_id=#{member}
        AND BINARY folder_name=BINARY CONVERT(X'#{name.unpack1('H*')}' USING utf8mb4) FOR UPDATE
      SQL
      if rows.empty?
        folder = create_mail_folder(member, name)
        return folder if folder
        issue.call("mail_folder", id, "no safe phpBB folder ID available; default placement retained")
        fallback
      elsif rows.one? && group_id?(rows.first.first)
        rows.first.first
      else
        issue.call("mail_folder", id, "ambiguous destination private folder; default placement retained")
        fallback
      end
    end

    def writable_folders?
      return @writable_folders if defined?(@writable_folders)
      @writable_folders = false
      return false if (%w[folder_id user_id folder_name pm_count] - columns("privmsgs_folder")).any?
      begin
        @db.require_transactional!(["privmsgs_folder"])
        @writable_folders = true
      rescue Invalid
        false
      end
    end

    def add_copy(id, sender, member, folder:, unread:, flags: {})
      @db.insert("privmsgs_to", { msg_id: id, author_id: sender, user_id: member, folder_id: folder,
        pm_unread: unread ? 1 : 0, pm_new: 0, pm_deleted: 0 }.merge(flags))
      if folder.positive?
        @db.query("UPDATE {prefix}privmsgs_folder SET pm_count=pm_count+1 WHERE folder_id=#{folder} AND user_id=#{member}")
      end
    end

    def representable_text?(text, table, column)
      limit, charset = @text_columns[[table, column]] ||= @db.query(<<~SQL).rows.first
        SELECT CHARACTER_MAXIMUM_LENGTH, CHARACTER_SET_NAME FROM information_schema.columns
        WHERE table_schema=DATABASE() AND table_name='{prefix}#{table}' AND column_name='#{column}'
      SQL
      return false unless text.valid_encoding? && limit && text.length <= limit.to_i
      return true if charset == "utf8mb4"
      return text.codepoints.all? { |point| point <= 0xffff } if %w[utf8 utf8mb3].include?(charset)
      return false unless charset&.match?(/\A[a-zA-Z0-9_]+\z/)

      @db.query("SELECT CONVERT(CONVERT(CONVERT(X'#{text.unpack1('H*')}' USING utf8mb4) USING #{charset}) USING utf8mb4)").rows.dig(0, 0) == text
    end

    def omitted(issue, id, reason)
      issue.call("mail_item", id, reason)
      false
    end

    def omit_read(issue, id, reason)
      omitted(issue, id, reason)
      nil
    end
  end
end
