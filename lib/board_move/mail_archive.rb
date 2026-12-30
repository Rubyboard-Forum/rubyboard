module BoardMove
  class MailArchive
    def initialize(source)
      @source = source
      @folders = {}
      @folder_owners = {}
    end

    def import_folder!(row, authors:)
      name = MailFolderRecord.validate!(row)
      owner_id = authors.fetch(row.fetch("member")) { raise Invalid, "Unknown mailbox folder owner" }
      eligible = @folder_owners.fetch(owner_id) do
        @folder_owners[owner_id] = ArchiveIdentity.joins(:member).where(member_id: owner_id)
          .where.not(status: "guest").where(members: { closed_at: nil }).exists?
      end
      raise Invalid, "Invalid mailbox folder owner" unless eligible
      definition = folder_for(owner_id, name)
      raise Invalid, "Repeated mailbox folder declaration" if definition.declared?
      definition.update!(declared: true)
      definition
    end

    def import!(row, expires_at:, created_at:, subject:)
      letter = ImportedMessage.create!(body: row.fetch("body"), subject: subject, source_details: row["details"], sent_state: row["sent_state"],
        sender_id: row.fetch("sender"), sent_copy: row.fetch("sent"), created_at: created_at, expires_at: expires_at)
      row.fetch("groups", []).each { |address| save_group(letter, address) }
      file_copy(letter, row.fetch("sender"), row["sent_labels"], sent: true)
      row.fetch("recipients").each_slice(250) do |copies|
        ImportedRecipient.insert_all!(copies.map do |copy|
          { imported_message_id: letter.id, member_id: copy.fetch("member"), kept: copy.fetch("kept"),
            blind: copy.fetch("blind"), opened: copy.fetch("read"), inbox: copy.fetch("inbox", true),
            opened_at: (Time.at(copy.fetch("read_at")).utc if copy.key?("read_at")), copy_state: copy["state"],
            via_group: copy.fetch("via_group", false), replied: copy.fetch("replied", false),
            forwarded: copy.fetch("forwarded", false), forwarded_message: copy.fetch("forwarded_message", false) }
        end)
        copies.each { |copy| file_copy(letter, copy.fetch("member"), copy["labels"], sent: false) }
      end
      letter
    end

    def self.export(package, at: Time.current)
      # Reuse the same available-letter scope for bodies and files. Its
      # retention cutoff is fixed before either pass, and the enclosing
      # export transaction provides a consistent database snapshot.
      available = ImportedMessage.available(at)
      ImportedMailFolder.where(declared: true).find_each do |folder|
        row = { "type" => "mail_folder", "member" => folder.member_id, "name" => folder.name }
        MailFolderRecord.validate!(row)
        package.add("mail_folder", **row.except("type"))
      end
      if ImportedMailFile.where.not(imported_message_id: ImportedMessage.select(:id)).exists?
        raise ImportedMailFile::Invalid, "Private file has no mail item"
      end
      available.preload(:recipients, :address_groups, filings: :imported_mail_folder).find_each(batch_size: 25) do |letter|
        labels = Hash.new { |hash, key| hash[key] = [] }
        letter.filings.sort_by(&:id).each do |entry|
          folder = entry.imported_mail_folder
          labels[[folder.member_id, entry.sent?]] << folder.name
        end
        copies = letter.recipients.sort_by(&:id).filter_map do |copy|
          # A deleted group delivery has no individual header. Dropping
          # via_group while keeping its name would disclose a blind address.
          next if copy.via_group? && !copy.kept?
          record = copy.transfer(labels[[copy.member_id, false]])
          if record["read_at"] && record["read_at"] >= letter.expires_at.to_i
            # A real fractional-second read at the end of the letter's life
            # cannot be expressed as a whole second strictly before its cutoff.
            record.delete("read_at")
            package.add("issue", kind: "mail_item", id: letter.id, reason: "read time outside transferable retention window")
          end
          record
        end
        fields = { "id" => letter.id, "sender" => letter.sender_id, "sent" => letter.sent_copy?,
          "recipients" => copies, "time" => letter.created_at.to_i, "imported_until" => letter.expires_at.to_i,
          "body" => letter.body, "subject" => letter.subject }.compact
        fields["details"] = letter.source_details if letter.source_details
        fields["sent_state"] = letter.sent_state if letter.sent_copy? && letter.sent_state
        sent_labels = labels[[letter.sender_id, true]]
        fields["sent_labels"] = sent_labels if letter.sent_copy? && sent_labels.any?
        groups = letter.address_groups.sort_by(&:id).map(&:transfer)
        fields["groups"] = groups if groups.any?
        package.add("mail_item", **MailItem.validate!(fields))
      end
      # Only load one encrypted file at a time. A parent-id subquery avoids
      # probing each envelope for attachments, including empty mailboxes.
      ImportedMailFile.where(imported_message_id: available.select(:id)).find_each(batch_size: 1) do |file|
        fields = { "id" => file.id, "mail" => file.imported_message_id, "name" => file.name, "downloads" => file.download_count,
          "released" => file.released_at.present?, "time" => file.created_at.to_i, "comment" => file.comment }.compact
        MailFile.validate!(fields)
        unless ImportedMailFile.display_name(fields.fetch("name")) == fields.fetch("name")
          raise ImportedMailFile::Invalid, "Private file has invalid stored metadata"
        end
        package.image("mail_file", file.verified_bytes, **fields)
      rescue ActiveRecord::Encryption::Errors::Base
        raise ImportedMailFile::Invalid, "Private file failed verification"
      end
    end

    private

    def file_copy(letter, owner_id, labels, sent:)
      return if labels.blank?
      labels.each do |name|
        folder = folder_for(owner_id, name)
        letter.filings.create!(imported_mail_folder_id: folder.id, sent: sent)
      end
    end

    def folder_for(owner_id, name)
      folders = @folders[owner_id] ||= ImportedMailFolder.where(member_id: owner_id).index_by(&:name)
      folders[name] ||= ImportedMailFolder.create!(member_id: owner_id, name: name)
    end

    def save_group(letter, address)
      unless address["retired"]
        reference = ImportReference.find_by(source: @source, kind: "group", original_id: address.fetch("id"))
        raise Invalid, "Mail group missing from access records" unless reference
      end
      name = address["name"] || reference.original_name
      name = "Group ##{address.fetch('id')}" unless MailItem.plain_name?(name, 255)
      letter.address_groups.create!(group_id: reference&.local_id, name: name, blind: address.fetch("blind"))
    end
  end
end
