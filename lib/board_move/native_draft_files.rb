require_relative "post_draft"

module BoardMove
  # MyBB stores files against posts, including invisible drafts. Never
  # resolve these as ordinary posts, even when two physical names coincide.
  module NativeDraftFiles
    def add_draft_file(row, bytes, target, issue:)
      skip = ->(reason) { issue.call("draft_file", row["id"], reason); false }
      return skip.call("No native draft file destination; retain the private package") unless @engine == "mybb18"
      PostDraft.validate_file!(row)
      return skip.call("Draft file held in source quarantine") unless row["released"]
      return skip.call("Draft file has no safely retained parent") unless target
      original = row.fetch("name")
      return skip.call("Active or executable draft file held for review") if active_file?(original, bytes)
      label, extension = binary_label(original, row.fetch("id"), File.extname(original).delete_prefix(".").downcase)
      unless setting("enableattachments") == "1" && @db.table_names.include?("attachtypes") && !native_type_review(extension)
        return skip.call("Destination attachment settings cannot support the draft file")
      end
      if target.fetch(:topic).positive?
        unless @accept_draft_counts
          return skip.call("Reply file held because MyBB recounts can include it in the public thread attachment count")
        end
        skip.call("Restoring a reply file by request; MyBB recounts may include it in the public thread attachment count")
      end

      post = target.fetch(:id)
      owner = target.fetch(:owner)
      forum = target.fetch(:forum)
      @db.require_transactional!(%w[attachments posts threads])
      rows = @db.query(<<~SQL).rows
        SELECT p.uid,p.fid,p.visible,t.fid,t.tid,t.visible,t.uid,t.firstpost
        FROM {prefix}posts p JOIN {prefix}threads t ON t.tid=p.tid
        WHERE p.pid=#{Integer(post)} FOR UPDATE
      SQL
      matches = rows.one? && rows.first.take(4) == [owner, forum, -2, forum]
      if target.fetch(:topic).zero?
        matches &&= rows.first.last(3) == [-2, owner, post]
      else
        matches &&= rows.first[4, 2] == [target.fetch(:topic), 1]
      end
      raise Invalid, "Unexpected native draft parent" unless matches

      physical = "post_#{owner}_#{row.fetch("time")}_#{SecureRandom.hex(16)}.attach"
      write_file(directory(setting("uploadspath")), physical, bytes)
      @db.insert("attachments", pid: post, uid: owner, filename: label, filetype: self.class::BINARY_TYPE,
        filesize: bytes.bytesize, attachname: physical, dateuploaded: row.fetch("time"), visible: 1, thumbnail: "",
        **download_counts.fields(row))
      skip.call("Display filename normalized for opaque draft download") if label != original
      true
    end

    private

    def read_mybb_files(owners, posts = nil)
      # Index every draft file before reading any public media, including
      # held files. A second name, hard link or avatar must not publish the
      # same bytes. Duplicate private references have no unique owner.
      @mybb_draft_files = {}
      each_native("a.aid,a.attachname", "attachments a JOIN {prefix}posts p ON p.pid=a.pid", "a.aid", "p.visible=-2") do |id, name|
        path = relative_media_path(directory(setting("uploadspath")), name)
        stat = storage(path).lstat
        key = [stat.dev, stat.ino]
        @mybb_draft_files[key] = @mybb_draft_files.key?(key) ? :ambiguous : id
      rescue Invalid, SystemCallError
        # The second pass reports unavailable files and rejects unbound IDs.
        next
      end

      columns = "a.aid,a.pid,a.attachname,#{optional_attachment_column('filename', joined: true)},a.filetype,a.uid,a.filesize,#{upload_time_column(joined: true)},p.visible,p.uid,#{download_counts.select_column(joined: true)}"
      table = "attachments a LEFT JOIN {prefix}posts p ON p.pid=a.pid"
      each_native(columns, table, "a.aid", "a.pid>0 AND a.visible=1") do |values|
        mybb_file_records(values, owners, posts).each { |record| yield(*record) }
      end
    end

    def mybb_file_records(values, owners, posts = nil)
      id, post, physical, name, mime, owner, size, time, status, author, downloads = values
      if status == 1
        if posts && !posts.include?(post)
          return [["issue", nil, { kind: "attachment", id: id, reason: "Attachment post excluded from published discussions" }]]
        end
        return post_media(id, post, name, name, mime, downloads, uploaded: time) { relative_media(directory(setting("uploadspath")), physical) }
      elsif status != -2
        return [["issue", nil, { kind: "attachment", id: id, reason: "Missing public post" }]]
      end
      unless owners.key?(post) && author == owner && owners[post] == owner
        raise Invalid, "Draft file lacks a verified owner and draft"
      end
      pattern = %r{\A(?:\d{6}/)?post_#{Integer(owner)}_(?:\d{1,10}_)?[0-9a-f]{32}\.attach\z}
      unless physical.is_a?(String) && physical.valid_encoding? && pattern.match?(physical)
        raise Invalid, "Unsafe or conflicting draft file path"
      end
      attrs = { id: id, draft: post, name: name, time: time, released: false, downloads: downloads }
      PostDraft.validate_file!(attrs.transform_keys(&:to_s))
      bytes = relative_media(directory(setting("uploadspath")), physical, draft_id: id)
      raise Invalid, "Draft file size does not match" unless size == bytes.bytesize
      [["draft_file", bytes, attrs]]
    rescue Invalid => error
      [["issue", nil, { kind: "draft_file", id: id, reason: error.message }]]
    end
  end
end
