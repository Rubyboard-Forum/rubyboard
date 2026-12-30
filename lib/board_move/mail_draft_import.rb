module BoardMove
  class MailDraftImport
    def initialize(source, authors, history, issues)
      @source, @authors, @history, @issues = source, authors, history, issues
      @seen = Set.new
    end

    def import(package)
      # A reply may point at a letter later in the file. Only resolve it
      # against a retained received copy from this particular import.
      package.each do |row|
        next unless row["type"] == "mail_draft"
        MailDraft.validate!(row)
        id = row.fetch("id")
        raise Invalid, "Duplicate private draft" unless @seen.add?(id)
        if (reason = @history.exclusion(package.engine, row))
          warn_about(id, reason)
          next
        end

        mapped = MailDraft.remap(row) { |member| @authors.fetch(member) { raise Invalid, "Unknown draft participant" } }
        members = [mapped["member"], *mapped["to"], *mapped["bcc"]].uniq
        unless ArchiveIdentity.where(member_id: members).where.not(status: "guest").count == members.size
          raise Invalid, "Invalid draft participant"
        end
        created = Time.at(row.fetch("time")).utc
        draft = ImportedMailDraft.create!(member_id: mapped.fetch("member"), created_at: created,
          subject: mapped.fetch("subject"), body: mapped.fetch("body"), addresses: JSON.generate(mapped.slice("to", "bcc")),
          expires_at: @history.window(package.engine, row) || created + PrivateMessage::RETENTION, **reply(mapped))
        yield id, draft.id
      end
    end

    private

    def reply(row)
      return {} unless row["reply"]
      owner = row.fetch("member")
      kind = row["reply_type"]
      raise Invalid, "Missing private draft reply type" unless kind
      id = ImportReference.find_by(source: @source, kind: kind, original_id: row["reply"])&.local_id
      if id && kind == "message" && ImportedMailDraft.direct_reply(owner, id)
        return { private_message_id: id }
      end
      if id && kind == "mail_item" && ImportedMailDraft.envelope_reply(owner, id)
        return { imported_message_id: id }
      end
      warn_about(row["id"], "reply omitted because the writer has no retained incoming copy")
      {}
    end

    def warn_about(id, reason)
      @issues << { "kind" => "mail_draft", "id" => id, "reason" => reason }
    end
  end
end
