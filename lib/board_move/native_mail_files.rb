require_relative "mail_file"

module BoardMove
  # phpBB shares an uploads directory and attachment table between posts
  # and private mail. Never resolve a private row against the post map.
  module NativeMailFiles
    def add_mail_file(row, bytes, target, issue:)
      id = row.fetch("id")
      skip = lambda do |reason|
        issue.call("mail_file", id, reason)
        false
      end
      return skip.call("No native private file destination; retain the private package") unless phpbb?
      return skip.call("Private file held in source quarantine") unless row["released"]
      return skip.call("Private file has no safely retained sender and delivery set") unless target
      original = row.fetch("name")
      return skip.call("Active or executable private file held for review") if active_file?(original, bytes)

      label, extension = binary_label(original, id, File.extname(original).delete_prefix(".").downcase)
      unless pm_extension_allowed?(extension)
        return skip.call("Destination PM download settings do not allow this file as an inert download")
      end
      unless verified_pm_readers?(target)
        raise Invalid, "Destination private file readers differ from retained copies"
      end
      @db.require_transactional!(%w[attachments privmsgs privmsgs_to])
      sender = target.fetch(:sender)
      message = target.fetch(:id)
      physical = "#{sender}_#{SecureRandom.hex(16)}"
      comment = CGI.escapeHTML(row["comment"].to_s)
      if comment.bytesize > 65_535 || comment.match?(/[^\u0000-\uFFFF]/)
        skip.call("Unrepresentable private file comment retained in the package")
        comment = ""
      end
      skip.call("Display filename normalized for inert PM download") if label != original
      write_file(directory(setting("upload_path")), physical, bytes)
      @db.insert("attachments", post_msg_id: message, in_message: 1, topic_id: 0, poster_id: sender, is_orphan: 0,
        physical_filename: physical, real_filename: label, attach_comment: comment, extension: extension,
        mimetype: self.class::BINARY_TYPE, filesize: bytes.bytesize, filetime: row["time"] || target.fetch(:time),
        **download_counts.fields(row))
      @db.update("privmsgs", "msg_id", message, message_attachment: 1)
      unless @warned_pm_deletion
        issue.call("mail_policy", row["mail"], "phpBB may allow sender downloads after sent-copy deletion while a recipient retains a copy")
        @warned_pm_deletion = true
      end
      true
    end

    private

    def pm_extension_allowed?(extension)
      return false unless setting("allow_pm_attach") == "1"
      return false unless (%w[extensions extension_groups] - @db.table_names).empty?
      return false unless /\A[a-z0-9]{1,8}\z/.match?(extension)
      rules = @types["pm.#{extension}"] ||= @db.query(<<~SQL).rows
        SELECT g.allow_in_pm,g.cat_id,g.download_mode FROM {prefix}extensions e
        LEFT JOIN {prefix}extension_groups g ON e.group_id=g.group_id
        WHERE LOWER(e.extension)='#{extension}' ORDER BY e.extension_id
      SQL
      rules == [[1, 0, 1]]
    end

    # phpBB's download handler also checks author_id, including on rows in
    # non-delivered folders. Only write when exactly the retained rows exist.
    def verified_pm_readers?(target)
      sender = target.fetch(:sender)
      rows = @db.query(<<~SQL).rows
        SELECT user_id,author_id,pm_deleted,folder_id FROM {prefix}privmsgs_to
        WHERE msg_id=#{Integer(target.fetch(:id))} FOR UPDATE
      SQL
      rows.all? { |member, author, deleted, folder|
        author == sender && deleted == 0 && (folder >= 0 || (member == sender && folder == -1))
      } && rows.map(&:first).tally == [sender, *target.fetch(:recipients)].tally
    end

    def read_mail_files(owners)
      @mail_paths = Set.new
      duplicate = Set.new
      each_native("attach_id,physical_filename", "attachments", "attach_id", "in_message<>0") do |_, path|
        label = File.basename(path.to_s.delete("\0"))
        duplicate << label unless @mail_paths.add?(label)
      end
      missing = owners.keys.to_set
      columns = "attach_id,post_msg_id,physical_filename,#{optional_attachment_column('real_filename')},#{optional_attachment_column('attach_comment')},poster_id,topic_id,filesize,#{upload_time_column},#{download_counts.select_column}"
      each_native(columns, "attachments", "attach_id", "in_message=1 AND is_orphan=0 AND post_msg_id>0") do |values|
        id, mail, path, name, comment, poster, topic, size, time, downloads = values
        missing.delete(mail)
        unless owners.key?(mail) && owners[mail] == poster && topic == 0
          raise Invalid, "Private file lacks a matching retained letter and sender"
        end
        unless path.is_a?(String) && path.valid_encoding? && /\A#{Integer(poster)}_[0-9a-f]{32}\z/.match?(path) && !duplicate.include?(path)
          raise Invalid, "Unsafe or ambiguous private file path"
        end
        raise Invalid, "Invalid private file metadata" unless [name, comment].all? { |s| s.is_a?(String) && s.valid_encoding? }
        attrs = { id: id, mail: mail, name: CGI.unescapeHTML(name), comment: CGI.unescapeHTML(comment), time: time, released: false, downloads: downloads }
        MailFile.validate!(attrs.transform_keys(&:to_s))
        bytes = relative_media(directory(setting("upload_path")), path)
        raise Invalid, "Private file size does not match" unless size == bytes.bytesize
        yield "mail_file", bytes, attrs
      rescue Invalid => error
        yield "issue", nil, { kind: "mail_file", id: id, reason: error.message }
      end
      missing.each do |id|
        yield "issue", nil, { kind: "mail_attachment", id: id, reason: "Letter declares files without matching attachments" }
      end
    end
  end
end
