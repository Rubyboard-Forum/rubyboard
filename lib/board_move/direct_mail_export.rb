module BoardMove
  # The short message format implies both sides still have the letter.
  # Use a full envelope for a survivor and move any retained reply link
  # into the same ID space without colliding with an imported letter.
  class DirectMailExport
    def initialize(package, at:)
      @package, @at = package, at
      @last_id = ImportedMessage.maximum(:id) || 0
      @links = {}
    end

    def write
      PrivateMessage.available(@at).find_each(batch_size: 64) do |message|
        next if message.sender_removed_at? && message.recipient_removed_at?
        fields = { id: message.id, sender: message.sender_id, time: message.created_at.to_i, body: message.body }
        fields[:details] = message.source_details if message.source_details
        fields[:imported_until] = message.imported_until.to_i if message.imported_until
        if message.has_subject?
          if MessageSubject.valid?(message.subject)
            fields[:subject] = message.subject
          else
            @package.add("issue", kind: "message_subject", id: message.id, reason: "invalid subject omitted")
          end
        end
        if message.sender_removed_at? || message.recipient_removed_at?
          write_survivor(message, fields)
          @links[message.id] = @last_id
        else
          stamp = read_stamp(message, fields[:imported_until])
          fields[:read_at] = stamp if stamp
          @package.add("message", **fields, recipient: message.recipient_id, read: !!message.read_at)
        end
      end
    end

    def transfer_key(id)
      @links.key?(id) ? ["mail_item", @links[id]] : ["message", id]
    end

    def relink(row)
      return row unless row["reply_type"] == "message" && (id = @links[row["reply"]])
      row.merge("reply_type" => "mail_item", "reply" => id)
    end

    private

    def write_survivor(message, fields)
      @last_id += 1
      kept = !message.recipient_removed_at?
      fields[:id] = @last_id
      fields[:imported_until] ||= (message.created_at.utc + PrivateMessage::RETENTION).to_i
      fields[:sent] = !message.sender_removed_at?
      copy = { member: message.recipient_id, blind: false, kept: kept, read: kept && !!message.read_at }
      if kept && (stamp = read_stamp(message, fields[:imported_until]))
        copy[:read_at] = stamp
      end
      fields[:recipients] = [copy]
      @package.add("mail_item", **MailItem.validate!(fields.deep_stringify_keys))
    end

    def read_stamp(message, deadline)
      return if !message.read_at || message.read_time_unknown?
      stamp = message.read_at.to_i
      if deadline && stamp >= deadline
        @package.add("issue", kind: "message", id: message.id, reason: "read time outside transferable retention window")
        return
      end
      stamp
    end
  end
end
