require "cgi"
require_relative "attachment_safety"
require_relative "file_downloads"
require_relative "source_file"
require_relative "native_mail_files"
require_relative "native_draft_files"
require "digest/md5"
require "json"
require "pathname"
require "securerandom"
require "set"
require "stringio"
require "strscan"
require_relative "../../app/models/board_image"

module BoardMove
  # Operates only on a stopped native forum clone. Native metadata joins the
  # caller's database transaction. Exclusive file creation and rollback keep
  # ordinary rehearsal failures from leaving uploaded media behind.
  class NativeMedia
    MAX_BYTES = BoardImage::MAX_BYTES
    MAX_ATTACHMENT_BYTES = 16 * 1024 * 1024
    BINARY_TYPE = "application/octet-stream"
    include AttachmentSafety
    include NativeMailFiles
    include NativeDraftFiles
    attr_reader :source_file_issues

    IMAGE_EXTENSIONS = %w[jpg jpeg jpe png gif bmp webp tiff tif ico avif heic heif].freeze

    def initialize(db, engine, root: ENV["MEDIA_ROOT"])
      @db, @engine = db, engine
      @files = []
      @filetime = Time.now.to_i
      @phpbb30_order = Hash.new(0)
      @phpbb30_times = Hash.new { |hash, post| hash[post] = Set.new }
      @source_file_issues = []
      @settings = {}
      @types = {}
      @accept_draft_counts = engine == "mybb18" && ENV["MYBB_DRAFT_COUNTS"] == "accept"
      if root && !root.empty?
        @root = Pathname.new(root)
        unless @root.absolute? && @root.directory? && @root.realpath == @root
          raise Invalid, "MEDIA_ROOT must be the absolute, real directory of an offline clone"
        end
      end
    end

    def identity
      return nil unless @root
      input = [@root.to_s, @root.stat.dev, @root.stat.ino, @settings.sort, @types.sort]
      input << "mybb-reply-counts-accepted" if @accept_draft_counts
      input
    end

    def add(row, bytes, member_id:, post_id:, topic_id:, forum_id:)
      avatar = row.fetch("type") == "avatar"
      document = row["type"] == "attachment"
      raise Invalid, "Unknown native media record" unless avatar || document || row["type"] == "image"
      SourceFile.read(row) unless avatar
      member = Integer(member_id || guest_id)
      raise Invalid, "Missing avatar member" if avatar && member <= 0
      member = guest_id if !avatar && member.zero?
      post = Integer(post_id) unless avatar
      topic = Integer(topic_id) unless avatar
      raise Invalid, "Missing media post or topic" if !avatar && (post <= 0 || topic <= 0 || Integer(forum_id) <= 0)
      if document
        reason = held_reason(row, bytes)
        if reason
          yield if block_given?
          return [binary_issue(row, reason)]
        end
        native_id, issues = write_binary(row, bytes, member, post, topic)
        yield native_id if block_given?
        return issues
      end
      jpeg = BoardImage.process!(StringIO.new(bytes), avatar: avatar)
      width, height = BoardImage.jpeg_size(jpeg)
      if avatar
        write_avatar(member, jpeg, width, height)
        yield member, Digest::SHA256.hexdigest(jpeg) if block_given?
      else
        native_id = write_image(row, member, post, topic, jpeg, width, height)
        if block_given?
          caption = phpbb? ? row["alt"] : display_label(row)
          yield native_id, Digest::SHA256.hexdigest(jpeg), caption
        end
        native_id
      end
    rescue BoardImage::Invalid => error
      raise Invalid, error.message
    end

    # Catalog paths always come from a native database, never from a
    # transfer file. Do not follow a renamed attachment or a linked file.
    def artwork_bytes(path, kind)
      check_artwork_path!(path, kind)
      raise Invalid, "Hard-linked artwork" unless storage(path).stat.nlink == 1
      media_bytes(path, limit: ArtworkRecord::MAX_BYTES)
    rescue SystemCallError
      raise Invalid, "Could not read artwork"
    end

    def write_artwork(path, kind, image)
      check_artwork_path!(path, kind)
      name = File.basename(path)
      raise Invalid, "Unsafe artwork filename" unless /\Arb(?:[a-f0-9]{14}|[a-f0-9]{16})\.(?:gif|png)\z/.match?(name)
      write_file(directory(File.dirname(path)), name, name.end_with?(".gif") ? image.gif : image.png)
    end

    def rollback
      @files.reverse_each do |path, inode|
        next unless path.exist?
        stat = path.lstat
        raise Invalid, "Media changed on the offline clone: #{path.basename}" unless stat.file? && stat.ino == inode
        path.unlink
      end
      @files.clear
    end

    def read(mail_owners: {}, draft_owners: {}, posts: nil, &emit)
      preserve = !phpbb? && posts && BoardMove.preserve_post_files?
      read_mail_files(mail_owners, &emit) if phpbb?
      @engine == "mybb18" ? read_mybb_files(draft_owners, posts, &emit) : read_post_media(posts, &emit)
      read_avatars(&emit)
      excluded_attachments(preserve ? posts : nil, draft_owners, &emit)
    end

    # Archive evidence is opaque and can never enter the ordinary media reader.
    # The caller prepares it before reading any public files, PM files or avatars.
    def guard_hidden_files(inodes, paths: [])
      @hidden_inodes = inodes.to_set
      @hidden_paths = paths.to_set
    end

    def hidden_attachment_path(id, physical, name: nil, folder: nil, custom: false)
      if smf? && !custom
        smf_attachment_path(id, folder, physical, name)
      else
        setting_name = phpbb? ? "upload_path" : smf? ? "custom_avatar_dir" : "uploadspath"
        relative_media_path(directory(setting(setting_name)), physical)
      end
    end

    def hidden_file_signature(path)
      stat = storage(path).lstat
      raise Invalid, "Not a regular evidence file" unless stat.file?
      file_signature(stat)
    rescue SystemCallError
      raise Invalid, "Evidence file unavailable"
    end

    def hidden_file_bytes(path, signature)
      actual = storage(path)
      bytes = File.open(actual, File::RDONLY | File::NOFOLLOW | File::NONBLOCK) do |file|
        stat = file.stat
        unless stat.file? && stat.nlink == 1 && file_signature(stat) == signature && stat.size.between?(1, MAX_ATTACHMENT_BYTES)
          raise Invalid, "Evidence file changed, shared or oversized"
        end
        file.binmode
        content = file.read(MAX_ATTACHMENT_BYTES + 1)
        unless content.is_a?(String) && content.bytesize == stat.size && file_signature(file.stat) == signature
          raise Invalid, "Evidence file changed during review"
        end
        content
      end
      bytes
    rescue SystemCallError
      raise Invalid, "Evidence file unavailable"
    end

    # References include ordinary, held, orphan, PM, draft, avatar and thumbnail
    # storage. Repeated references must not be assigned to an evidence parent.
    def each_hidden_file_reference
      if phpbb?
        each_native("attach_id,physical_filename,thumbnail", "attachments", "attach_id", "1=1") do |id, physical, thumb|
          reference_path(-> { hidden_attachment_path(id, physical) }) { |path| yield path }
          if thumb != 0
            reference_path(-> { hidden_attachment_path(id, "thumb_#{physical}") }) { |path| yield path }
          end
        end
        each_native("user_id,user_avatar,user_avatar_type", "users", "user_id", "user_avatar<>''") do |member, name, type|
          reference_path(-> { phpbb_avatar_path(member, name, type) }) { |path| yield path }
        end
      elsif smf?
        each_native("id_attach,id_folder,filename,file_hash,attachment_type", "attachments", "id_attach", "1=1") do |id, folder, name, hash, type|
          reference_path(-> { hidden_attachment_path(id, type == 1 ? name : hash, name: name, folder: folder, custom: type == 1) }) { |path| yield path }
        end
        each_native("id_member,avatar", "members", "id_member", "avatar<>''") do |_, name|
          reference_path(-> { relative_media_path(directory(setting("avatar_directory")), name) }) { |path| yield path }
        end
      else
        each_native("aid,attachname,thumbnail", "attachments", "aid", "1=1") do |id, physical, thumb|
          reference_path(-> { hidden_attachment_path(id, physical) }) { |path| yield path }
          unless thumb.to_s.empty? || thumb == "SMALL"
            reference_path(-> { hidden_attachment_path(id, thumb) }) { |path| yield path }
          end
        end
        each_native("uid,avatar,avatartype", "users", "uid", "avatar<>''") do |_, name, type|
          reference_path(-> { mybb_avatar_path(name, type) }) { |path| yield path }
        end
      end
    end

    private

    def check_artwork_path!(path, kind)
      parts = path.is_a?(String) ? path.split("/", -1) : []
      base = if smf?
        kind == "icon" ? %w[Themes default images post] : %w[Smileys]
      else
        ["images", kind == "icon" ? "icons" : "smilies"]
      end
      unless parts.first(base.size) == base && parts.length.between?(base.size + 1, base.size + 6) &&
          parts.all? { |s| /\A[a-zA-Z0-9_-][a-zA-Z0-9_. -]{0,127}\z/.match?(s) } &&
          parts.last.match?(/\.(gif|png|jpe?g)\z/i)
        raise Invalid, "Unexpected artwork path"
      end
    end

    def file_signature(stat) = [stat.dev, stat.ino, stat.nlink, stat.size, stat.mtime, stat.ctime]

    def reference_path(resolve)
      path = resolve.call
      yield path
    rescue Invalid, SystemCallError, ArgumentError
      # An unsafe or missing reference cannot be read by the native media resolver.
      # The selected evidence record is checked separately and receives an issue.
      nil
    end

    def phpbb? = @engine.start_with?("phpbb")
    def smf? = @engine.start_with?("smf")
    def guest_id = phpbb? ? 1 : 0

    def setting(key)
      @settings.fetch(key) do
        table, name, value = phpbb? ? %w[config config_name config_value] :
          smf? ? %w[settings variable value] : %w[settings name value]
        @settings[key] = @db.query("SELECT #{value} FROM {prefix}#{table} WHERE #{name}='#{key}'").rows.dig(0, 0).to_s
      end
    end

    def storage(path, base: @root)
      raise Invalid, "Set MEDIA_ROOT for native media" unless @root && base
      text = path.to_s
      raise Invalid, "Unsafe media storage path" if text.empty? || text.include?("\\") || text.include?("\0") || text.split("/").include?("..")
      requested = Pathname.new(text)
      requested = base.join(requested) unless requested.absolute?
      requested = requested.cleanpath
      unless requested.to_s.start_with?(@root.to_s + "/") && requested.realpath == requested
        raise Invalid, "Media path must be inside MEDIA_ROOT without symlinks"
      end
      requested
    rescue SystemCallError
      raise Invalid, "Native media path is missing or inaccessible"
    end

    def directory(path)
      actual = storage(path)
      raise Invalid, "Native media directory missing" unless actual.directory?
      actual
    end

    def write_file(dir, name, bytes)
      raise Invalid, "Unsafe generated media filename" unless /\A[\w.-]+\z/.match?(name)
      path = dir.join(name)
      File.open(path, File::WRONLY | File::CREAT | File::EXCL | File::NOFOLLOW, 0o640) do |file|
        @files << [path, file.stat.ino]
        file.binmode
        file.write(bytes)
        file.fsync
      end
    rescue SystemCallError
      raise Invalid, "Could not create native media file; check clone storage permissions and collisions"
    end

    def media_bytes(path, limit: MAX_ATTACHMENT_BYTES, draft_id: nil)
      actual = storage(path)
      bytes = File.open(actual, File::RDONLY | File::NOFOLLOW | File::NONBLOCK) do |file|
        stat = file.stat
        raise Invalid, "Not a regular media file" unless stat.file?
        if @hidden_inodes&.include?([stat.dev, stat.ino]) || @hidden_paths&.include?(actual)
          raise Invalid, "Physical file belongs to restricted historical evidence"
        end
        if @mybb_draft_files && @mybb_draft_files[[stat.dev, stat.ino]] != draft_id
          raise Invalid, "Physical file shared with a draft or changed during review"
        end
        raise Invalid, "Native media file empty or oversized" unless stat.size.between?(1, limit)
        file.binmode
        file.read(limit + 1)
      end
      raise Invalid, "Native media file empty or oversized" unless bytes && bytes.bytesize.between?(1, limit)
      bytes
    rescue SystemCallError
      raise Invalid, "Native media file could not be read"
    end

    def relative_media_path(base, name)
      raise Invalid, "Unsafe native media filename" if name.to_s.match?(/[\\\x00]/)
      path = Pathname.new(name.to_s)
      if path.absolute? || path.to_s.empty? || path.each_filename.any? { |part| part == ".." } ||
          path.to_s.match?(/\A[a-z]+:/i)
        raise Invalid, "Unsafe native media filename"
      end
      base.join(path)
    end

    def relative_media(base, name, limit: MAX_ATTACHMENT_BYTES, draft_id: nil)
      media_bytes(relative_media_path(base, name), limit: limit, draft_id: draft_id)
    end

    def emit_media(kind, id, attrs)
      bytes = yield
      BoardImage.process!(StringIO.new(bytes), avatar: true)
      [kind, bytes, attrs]
    rescue Invalid, BoardImage::Invalid => error
      ["issue", nil, { kind: kind, id: id, reason: error.message }]
    end

    def download_counts
      @download_counts ||= FileDownloads.new(@db, @engine)
    end

    def post_media(id, post, name, alt, mime, downloads, uploaded: nil, comment: nil)
      bytes = yield
      metadata, records = source_file_metadata(id, filename: name, uploaded: uploaded, comment: comment)
      name = name.to_s
      if !name.valid_encoding? || name.include?("\0") || name.strip.empty?
        name = "attachment-#{id}"
        records << ["issue", nil, { kind: "attachment", id: id, reason: "Original filename missing; generated a label" }]
      end
      if claimed_image?(name, mime, bytes)
        begin
          BoardImage.process!(StringIO.new(bytes))
          description = !alt.to_s.valid_encoding? || alt.to_s.strip.empty? ? name : alt.to_s
          cleaned = description.gsub(/[[:cntrl:]\u2028\u2029]/, " ").strip[0, 250]
          cleaned = "Photo #{id}" if cleaned.empty?
          if cleaned != description
            records << ["issue", nil, { kind: "image", id: id, reason: "Image description normalised for import" }]
          end
          return records << ["image", bytes, { id: id, post: post, alt: cleaned, downloads: downloads, **metadata }]
        rescue BoardImage::Invalid
          records << ["issue", nil, { kind: "attachment", id: id, reason: "Image validation failed; original bytes preserved in quarantine" }]
        end
      end
      records << ["attachment", bytes, { id: id, post: post, name: name, downloads: downloads, **metadata }]
    rescue Invalid => error
      [["issue", nil, { kind: "attachment", id: id, reason: error.message }]]
    end

    # Optional native fields deliberately stay independent of the display
    # label and alt text. A malformed field cannot erase other valid fields
    # or the underlying attachment bytes.
    def source_file_metadata(id, filename:, uploaded: nil, comment: nil)
      metadata = {}
      issues = []
      { "filename" => filename, "uploaded" => uploaded, "comment" => comment }.each do |key, value|
        next if value.nil? || (key == "filename" && value == "")
        begin
          SourceFile.validate!({ key => value })
          metadata[key] = value
        rescue Invalid
          issues << ["issue", nil, { kind: "source_file", id: id, reason: "Invalid original #{key} omitted" }]
        end
      end
      [metadata.empty? ? {} : { source_file: metadata }, issues]
    end

    def attachment_columns
      @attachment_columns ||= @db.query("SHOW COLUMNS FROM {prefix}attachments").rows.to_h { |name, type, *_| [name, type] }
    end

    def optional_attachment_column(name, joined: false)
      return "NULL" unless attachment_columns.key?(name)
      joined ? "a.#{name}" : name
    end

    def upload_time_column(joined: false)
      name = phpbb? ? "filetime" : "dateuploaded"
      optional_attachment_column(name, joined: joined)
    end

    def decoded_file_text(value)
      value.is_a?(String) && value.valid_encoding? ? CGI.unescapeHTML(value) : value
    end

    def source_file_issue(row, reason)
      label = row["type"] == "image" ? "Photo" : "Document"
      @source_file_issues << { "kind" => "source_file", "id" => row.fetch("id"), "reason" => "#{label}. #{reason}" }
    end

    # Select a representable native integer timestamp. The source metadata
    # remains independent, including when a legacy schema has no time field.
    def upload_time_fields(row, post)
      name = phpbb? ? "filetime" : "dateuploaded"
      source = SourceFile.read(row)&.fetch("uploaded", nil)
      type = attachment_columns[name]
      limit = if type
        begin
          [BoardTransfer::Counter.limit(type), 4_294_967_295].min
        rescue BoardTransfer::Invalid
          nil
        end
      end
      unless limit
        source_file_issue(row, "Original upload time cannot be represented in the native attachment column") if source
        return {}
      end
      stamp = phpbb? ? @filetime : Time.now.to_i
      if @engine == "phpbb30"
        stamp -= @phpbb30_order[post]
        @phpbb30_order[post] += 1
      end
      if source
        if source <= limit
          stamp = source
        else
          source_file_issue(row, "Original upload time exceeds the native attachment column range")
        end
      end
      # Keep the generated fallback representable even when a reduced legacy
      # column cannot store the current Unix time. This is not a source time.
      unless stamp.between?(0, limit)
        source_file_issue(row, "Generated upload time adjusted to fit the native attachment column") unless source
        stamp = stamp.clamp(0, limit)
      end
      if @engine == "phpbb30"
        taken = @phpbb30_times[post]
        if taken.include?(stamp)
          previous = stamp
          stamp -= 1 while stamp.positive? && taken.include?(stamp)
          if taken.include?(stamp)
            stamp = previous + 1
            stamp += 1 while stamp <= limit && taken.include?(stamp)
          end
          raise Invalid, "No distinct native attachment upload time available" unless stamp.between?(0, limit)
          source_file_issue(row, "Upload timestamp adjusted to preserve distinct phpBB 3.0 attachment slots")
        end
        taken.add(stamp)
      end
      { name => stamp }
    end

    def claimed_image?(name, mime, bytes)
      extension = name[/\.[a-z0-9]{1,8}\z/i].to_s.downcase
      mime = mime.to_s.downcase
      return true if %w[.jpg .jpeg .jpe .png].include?(extension) || %w[image/jpeg image/pjpeg image/png].include?(mime)
      # Explicit document/binary metadata must not be converted into a photo,
      # even if its payload happens to have an image signature.
      extension.empty? && mime.empty? && bytes.start_with?(BoardImage::JPEG_HEADER, BoardImage::PNG_HEADER)
    end

    def display_label(row)
      label = row["alt"].to_s.gsub(/[^\p{Alnum} ._-]/u, " ").strip[0, 50]
      label = "rubyboard-image-#{Integer(row.fetch('id'))}" if label.empty?
      return label if label.match?(/\.jpg\z/i)
      "#{label}.jpg"
    end

    def write_image(row, member, post, topic, jpeg, width, height)
      write_attachment_file(row, display_label(row), jpeg, member, post, topic,
        counts: download_counts.fields(row), extension: "jpg", mime_type: "image/jpeg", width: width, height: height, comment: CGI.escapeHTML(row["alt"].to_s))
    end

    def binary_issue(row, reason)
      { "kind" => "attachment", "id" => row.fetch("id"), "reason" => reason }
    end

    def held_reason(row, bytes)
      return "Attachment held in source quarantine" unless row["released"] == true
      raise Invalid, "Empty or oversized binary attachment" unless bytes.is_a?(String) && bytes.bytesize.between?(1, MAX_ATTACHMENT_BYTES)
      "Active or executable attachment held for review" if active_file?(row.fetch("name").to_s, bytes)
    end

    def write_binary(row, bytes, member, post, topic)
      original = row.fetch("name").to_s
      extension = File.extname(original).delete_prefix(".").downcase
      label, extension = binary_label(original, row.fetch("id"), extension)
      issues = []
      issues << binary_issue(row, "Display filename normalised for inert native download") unless label == original
      if (reason = native_type_review(extension))
        issues << binary_issue(row, reason)
      end
      native_id = write_attachment_file(row, label, bytes, member, post, topic, counts: download_counts.fields(row), extension: extension, mime_type: BINARY_TYPE)
      [native_id, issues]
    end

    def binary_label(original, id, extension)
      name = original.tr("\\", "/").split("/").last.to_s
      # The physical path never uses this string. Also use a generic suffix
      # for quarantined image formats, so native templates don't embed them.
      stem = File.basename(name, File.extname(name)).gsub(/[^a-zA-Z0-9._ -]/, "_").strip
      stem = stem.gsub(/\A[. ]+|[. ]+\z/, "")[0, 100]
      stem = "attachment-#{Integer(id)}" if stem.empty?
      safe_extension = /\A[a-z0-9]{1,8}\z/.match?(extension) && !IMAGE_EXTENSIONS.include?(extension) ? extension : "bin"
      stem = "#{stem}.#{extension}" if IMAGE_EXTENSIONS.include?(extension)
      ["#{stem}.#{safe_extension}", safe_extension]
    end

    def native_type_review(extension)
      tables = (@tables ||= @db.table_names)
      if phpbb? && %w[extensions extension_groups].all? { |table| tables.include?(table) }
        rows = @types[extension] ||= @db.query("SELECT g.allow_group,g.allowed_forums,g.cat_id FROM {prefix}extensions e JOIN {prefix}extension_groups g ON e.group_id=g.group_id WHERE e.extension='#{extension}' ORDER BY e.extension_id").rows
        unless rows.any? { |allowed, forums, category| allowed == 1 && forums.to_s.empty? && category.zero? }
          return "Native attachment extension is unavailable or restricted; review download policy"
        end
      elsif @engine == "mybb18" && tables.include?("attachtypes")
        rows = @types[extension] ||= @db.query("SELECT enabled,forums FROM {prefix}attachtypes WHERE extension='#{extension}' ORDER BY atid").rows
        unless rows.any? { |enabled, forums| enabled == 1 && forums == "-1" }
          return "Native attachment type is unavailable or restricted; review download policy"
        end
      end
      nil
    end

    def write_attachment_file(row, label, bytes, member, post, topic, counts:, extension:, mime_type:, width: 0, height: 0, comment: "")
      @db.require_transactional!(%w[attachments])
      if phpbb?
        @db.require_transactional!(%w[posts topics])
        dir = directory(setting("upload_path"))
        name = "#{member}_#{SecureRandom.hex(16)}"
        write_file(dir, name, bytes)
        # phpBB 3.0 numbers inline slots by descending upload time. A
        # same-second tie can swap two files on the next page load.
        time_fields = upload_time_fields(row, post)
        attachment = @db.insert("attachments", post_msg_id: post, topic_id: topic, poster_id: member, is_orphan: 0,
          physical_filename: name, real_filename: label, attach_comment: comment,
          extension: extension, mimetype: mime_type, filesize: bytes.bytesize, **time_fields, **counts)
        @db.update("posts", "post_id", post, post_attachment: 1)
        @db.update("topics", "topic_id", topic, topic_attachment: 1)
        attachment
      elsif smf?
        if SourceFile.read(row)&.key?("uploaded")
          source_file_issue(row, "SMF has no native attachment upload timestamp")
        end
        write_smf_attachment(label, bytes, width, height, post: post, extension: extension, mime_type: mime_type, counts: counts)
      else
        @db.require_transactional!(%w[threads])
        dir = directory(setting("uploadspath"))
        name = "post_#{member}_#{SecureRandom.hex(16)}.attach"
        write_file(dir, name, bytes)
        attachment = @db.insert("attachments", pid: post, uid: member, filename: label, filetype: mime_type,
          filesize: bytes.bytesize, attachname: name, visible: 1, thumbnail: "", **upload_time_fields(row, post), **counts)
        @db.query("UPDATE {prefix}threads SET attachmentcount=attachmentcount+1 WHERE tid=#{topic}")
        attachment
      end
    end

    def write_avatar(member, jpeg, width, height)
      if phpbb?
        empty_avatar!("users", "user_id", member, "user_avatar")
        name = "#{avatar_salt}_#{member}.jpg"
        write_file(directory(setting("avatar_path")), name, jpeg)
        type = @engine == "phpbb30" ? 1 : "avatar.driver.upload"
        @db.update("users", "user_id", member, user_avatar: "#{member}_#{Time.now.to_i}.jpg", user_avatar_type: type,
          user_avatar_width: width, user_avatar_height: height)
      elsif smf?
        empty_avatar!("members", "id_member", member, "avatar")
        @db.require_transactional!(%w[attachments])
        existing = @db.query("SELECT id_attach FROM {prefix}attachments WHERE id_member=#{member} AND id_msg=0 LIMIT 1").rows
        raise Invalid, "Destination member already has uploaded avatar" unless existing.empty?
        write_smf_attachment("avatar_#{member}_#{SecureRandom.hex(8)}.jpg", jpeg, width, height, member: member)
      else
        empty_avatar!("users", "uid", member, "avatar")
        path = setting("avataruploadpath")
        dir = directory(path)
        raise Invalid, "MyBB avataruploadpath must be relative to MEDIA_ROOT" if Pathname.new(path).absolute?
        name = "avatar_#{member}_#{SecureRandom.hex(8)}.jpg"
        write_file(dir, name, jpeg)
        @db.update("users", "uid", member, avatar: "#{path.sub(%r{/+$}, '')}/#{name}", avatardimensions: "#{width}|#{height}", avatartype: "upload")
      end
    end

    def empty_avatar!(table, key, member, column)
      @db.require_transactional!([table])
      rows = @db.query("SELECT #{column} FROM {prefix}#{table} WHERE #{key}=#{member} FOR UPDATE").rows
      raise Invalid, "Destination member missing or already has an avatar" unless rows == [[""]]
    end

    def avatar_salt
      salt = setting("avatar_salt")
      raise Invalid, "Unsafe or missing phpBB avatar salt" unless /\A[A-Za-z0-9_-]{1,80}\z/.match?(salt)
      salt
    end

    def write_smf_attachment(name, bytes, width, height, post: 0, member: 0, counts: {}, extension: "jpg", mime_type: "image/jpeg")
      hash = SecureRandom.hex(20)
      folder = Integer(setting("currentAttachmentUploadDir"), exception: false).to_i
      folder = 1 if folder.zero?
      custom = member.positive? && (@engine == "smf21" || setting("custom_avatar_enabled") == "1")
      # SMF 2.0's 20-character MIME column predates application/octet-stream.
      # Empty MIME uses the native non-inline binary download fallback.
      stored_type = @engine == "smf20" && mime_type == BINARY_TYPE ? "" : mime_type
      attach = @db.insert("attachments", id_msg: post, id_member: member, id_folder: folder,
        attachment_type: custom ? 1 : 0, filename: name, file_hash: hash, fileext: extension, size: bytes.bytesize,
        width: width, height: height, mime_type: stored_type, approved: 1, **counts)
      dir = custom ? directory(setting("custom_avatar_dir")) : smf_directory(folder)
      physical = custom ? name : smf_filename(attach, hash)
      write_file(dir, physical, bytes)
      attach
    end

    def smf_filename(id, hash)
      raise Invalid, "Unsupported legacy SMF attachment filename" unless /\A[a-fA-F0-9]{40}\z/.match?(hash.to_s)
      "#{Integer(id)}_#{hash}#{@engine == 'smf21' ? '.dat' : ''}"
    end

    def read_smf_attachment(id, folder, hash, name, limit: MAX_ATTACHMENT_BYTES)
      media_bytes(smf_attachment_path(id, folder, hash, name), limit: limit)
    end

    def smf_attachment_path(id, folder, hash, name)
      dir = smf_directory(folder)
      if @engine == "smf20" && hash.to_s.empty?
        # Older migrated files can still use SMF's pre-hash naming scheme.
        # Match its ASCII resolver and never guess a non-ASCII transliteration.
        raise Invalid, "Unsupported legacy SMF attachment filename" unless name.ascii_only? &&
          /\A[a-zA-Z0-9 ._-]+\z/.match?(name)
        clean = name.gsub(/\s/, "_")
        encoded = "#{Integer(id)}_#{clean.tr('.', '_')}#{Digest::MD5.hexdigest(clean)}"
        plain = clean.gsub(/\.{2,}/, ".")
        raise Invalid, "Unsafe legacy SMF attachment filename" if %w[. ..].include?(plain)
        encoded_path = dir.join(encoded)
        physical = encoded_path.exist? || encoded_path.symlink? ? encoded : plain
      else
        physical = smf_filename(id, hash)
      end
      relative_media_path(dir, physical)
    end

    def smf_directory(folder)
      raw = setting("attachmentUploadDir")
      paths = if @engine == "smf21" && raw.start_with?("{", "[")
        JSON.parse(raw)
      elsif @engine == "smf20" && raw.start_with?("a:")
        parse_smf_serialized_paths(raw)
      end
      if paths.is_a?(Hash)
        directory(paths[folder.to_s])
      elsif paths.is_a?(Array)
        directory(paths[folder])
      else
        directory(raw)
      end
    rescue JSON::ParserError
      raise Invalid, "Malformed SMF attachment folders"
    end

    # SMF 2.0 serializes the folder map in PHP. Only integer keys and string
    # paths are recognised. No objects, recursion or PHP execution.
    def parse_smf_serialized_paths(raw)
      scanner = StringScanner.new(raw.b)
      raise Invalid, "Malformed SMF attachment folder list" unless scanner.scan(/a:[0-9]+:\{/)
      count = scanner.matched[/[0-9]+/].to_i
      raise Invalid, "Too many SMF attachment folders" unless count.between?(1, 128)
      paths = {}
      count.times do
        raise Invalid, "Malformed SMF attachment folder key" unless scanner.scan(/i:[0-9]+;/)
        key = scanner.matched[/[0-9]+/]
        raise Invalid, "Malformed SMF attachment folder path" unless scanner.scan(/s:[0-9]+:"/)
        length = scanner.matched[/[0-9]+/].to_i
        raise Invalid, "Invalid SMF attachment folder path" unless length.between?(1, 4096)
        path = scanner.peek(length).force_encoding(Encoding::UTF_8)
        raise Invalid, "Truncated SMF attachment folder path" unless path.bytesize == length
        scanner.pos += length
        raise Invalid, "Malformed SMF attachment folder path" unless path.valid_encoding? && scanner.scan(/";/) && !paths.key?(key)
        paths[key] = path
      end
      raise Invalid, "Malformed SMF attachment folder list" unless scanner.scan(/\}/) && scanner.eos?
      paths
    end

    def each_native(columns, table, key, condition)
      last = 0
      loop do
        rows = @db.query("SELECT #{columns} FROM {prefix}#{table} WHERE #{key}>#{last} AND (#{condition}) ORDER BY #{key} LIMIT 128").rows
        break if rows.empty?
        rows.each { |row| yield row }
        last = Integer(rows.last.first)
      end
    end

    def read_post_media(posts)
      if phpbb?
        each_native("attach_id,post_msg_id,physical_filename,#{optional_attachment_column('real_filename')},#{optional_attachment_column('attach_comment')},mimetype,#{download_counts.select_column},#{upload_time_column}", "attachments", "attach_id", "is_orphan=0 AND in_message=0 AND post_msg_id>0") do |id, post, physical, name, comment, mime, downloads, uploaded|
          if posts && !posts.include?(post)
            yield "issue", nil, { kind: "attachment", id: id, reason: "Attachment post excluded from published discussions" }
            next
          end
          if @mail_paths.include?(File.basename(physical.to_s.delete("\0")))
            yield "issue", nil, { kind: "attachment", id: id, reason: "Physical file shared with a private message" }
            next
          end
          name = decoded_file_text(name)
          comment = decoded_file_text(comment)
          alt = comment.to_s.empty? ? name : comment
          post_media(id, post, name, alt, mime, downloads, uploaded: uploaded, comment: comment) { relative_media(directory(setting("upload_path")), physical) }
            .each { |record| yield(*record) }
        end
      elsif smf?
        each_native("id_attach,id_msg,id_folder,#{optional_attachment_column('filename')},file_hash,mime_type,#{download_counts.select_column}", "attachments", "id_attach", "id_msg>0 AND attachment_type=0 AND approved=1") do |id, post, folder, name, hash, mime, downloads|
          if posts && !posts.include?(post)
            yield "issue", nil, { kind: "attachment", id: id, reason: "Attachment post excluded from published discussions" }
            next
          end
          display_name = decoded_file_text(name)
          post_media(id, post, display_name, display_name, mime, downloads) { read_smf_attachment(id, folder, hash, name) }
            .each { |record| yield(*record) }
        end
      end
    end

    def excluded_attachments(posts, draft_owners)
      if phpbb?
        each_native("attach_id,in_message", "attachments", "attach_id", "is_orphan<>0 OR in_message NOT IN (0,1) OR post_msg_id=0") do |id, in_message|
          reason = in_message == 1 ? "Orphaned private file" : "Attachment is orphaned"
          yield "issue", nil, { kind: "attachment", id: id, reason: reason }
        end
      elsif posts
        fields, key, condition = if smf?
          ["id_attach,id_msg,approved,#{optional_attachment_column('filename')},size,file_hash,id_folder,NULL", "id_attach",
           "attachment_type=0 AND ((id_msg>0 AND approved<>1) OR (id_msg=0 AND id_member=0))"]
        else
          ["aid,pid,visible,#{optional_attachment_column('filename')},filesize,attachname,NULL,#{upload_time_column}", "aid", "pid=0 OR visible<>1"]
        end
        each_native("#{fields},#{download_counts.select_column}", "attachments", key, condition) do |row|
          held_post_file(row, posts, draft_owners).each { |record| yield(*record) }
        end
      elsif smf?
        each_native("id_attach,approved", "attachments", "id_attach", "attachment_type=0 AND ((id_msg>0 AND approved<>1) OR (id_msg=0 AND id_member=0))") do |id, approved|
          reason = approved == 1 ? "Attachment is orphaned" : "Attachment is unapproved"
          yield "issue", nil, { kind: "attachment", id: id, reason: reason }
        end
      else
        each_native("aid,pid", "attachments", "aid", "pid=0 OR visible<>1") do |id, post|
          reason = post.zero? ? "Attachment is orphaned" : "Attachment is unapproved or removed"
          yield "issue", nil, { kind: "attachment", id: id, reason: reason }
        end
      end
    end

    # Only the native pending state is eligible. The discussion reader
    # supplies the complete set of retained, published post IDs. MyBB's
    # draft inode index also guards this read against alternate paths.
    def held_post_file(row, posts, draft_owners)
      id, post, state, name, size, physical, folder, uploaded, downloads = row
      raise Invalid, "Attachment is orphaned" unless post.is_a?(Integer) && post.positive?
      raise Invalid, "Attachment is removed or has an unknown approval state" unless state == 0
      raise Invalid, "Unapproved draft attachment omitted" if @engine == "mybb18" && draft_owners.key?(post)
      raise Invalid, "Unapproved attachment has no retained published post" unless posts.include?(post)
      raise Invalid, "Invalid unapproved attachment storage" unless physical.is_a?(String) && physical.valid_encoding?
      raise Invalid, "Invalid unapproved attachment name" unless name.is_a?(String) && name.valid_encoding?
      label = smf? ? decoded_file_text(name) : name
      unless label.valid_encoding? && label.bytesize.between?(1, 1024) && !label.include?("\0")
        raise Invalid, "Invalid unapproved attachment name"
      end
      bytes = if smf?
        read_smf_attachment(id, folder, physical, name)
      else
        relative_media(directory(setting("uploadspath")), physical)
      end
      raise Invalid, "Unapproved attachment size does not match" unless size == bytes.bytesize
      # Never pass pending content to the image decoder or inline renderer.
      metadata, issues = source_file_metadata(id, filename: label, uploaded: uploaded)
      issues + [["attachment", bytes, { id: id, post: post, name: label, released: false, downloads: downloads, **metadata }],
       ["issue", nil, { kind: "attachment", id: id, reason: "Unapproved attachment retained on hold for review" }]]
    rescue Invalid => error
      [["issue", nil, { kind: "attachment", id: id, reason: error.message }]]
    end

    def phpbb_avatar_path(member, name, type)
      if [1, "avatar.driver.upload"].include?(type)
        match = /\A([0-9]+)(?:_[0-9]+)?\.(jpe?g|png)\z/i.match(name)
        raise Invalid, "Unsupported phpBB uploaded avatar filename" unless match && match[1].to_i == member
        relative_media_path(directory(setting("avatar_path")), "#{avatar_salt}_#{member}.#{match[2]}")
      elsif [3, "avatar.driver.local"].include?(type)
        relative_media_path(directory(setting("avatar_gallery_path")), name)
      else
        raise Invalid, "Remote or unsupported avatar"
      end
    end

    def mybb_avatar_path(name, type)
      raise Invalid, "Remote or unsupported avatar" unless %w[upload gallery].include?(type)
      base = type == "upload" ? directory(setting("avataruploadpath")) : directory("images/avatars")
      stored = storage(name.split("?", 2).first)
      raise Invalid, "Avatar outside its native storage directory" unless stored.to_s.start_with?(base.to_s + "/")
      stored
    end

    def read_avatars
      if phpbb?
        each_native("user_id,user_avatar,user_avatar_type", "users", "user_id", "user_avatar<>''") do |member, name, type|
          yield(*emit_media("avatar", member, { member: member }) do
            media_bytes(phpbb_avatar_path(member, name, type), limit: MAX_BYTES)
          end)
        end
      elsif smf?
        members_with_avatars = Set.new
        each_native("id_member,avatar", "members", "id_member", "avatar<>''") do |member, name|
          members_with_avatars << member
          yield(*emit_media("avatar", member, { member: member }) { relative_media(directory(setting("avatar_directory")), name, limit: MAX_BYTES) })
        end
        each_native("id_attach,id_member,id_folder,filename,file_hash,attachment_type", "attachments", "id_attach", "id_msg=0 AND id_member>0 AND attachment_type IN (0,1)") do |id, member, folder, name, hash, type|
          if members_with_avatars.include?(member)
            yield "issue", nil, { kind: "avatar", id: id, reason: "Additional native avatar record" }
            next
          end
          members_with_avatars << member
          yield(*emit_media("avatar", member, { member: member }) do
            if type == 1
              relative_media(directory(setting("custom_avatar_dir")), name, limit: MAX_BYTES)
            else
              read_smf_attachment(id, folder, hash, name, limit: MAX_BYTES)
            end
          end)
        end
      else
        each_native("uid,avatar,avatartype", "users", "uid", "avatar<>''") do |member, name, type|
          yield(*emit_media("avatar", member, { member: member }) do
            media_bytes(mybb_avatar_path(name, type), limit: MAX_BYTES)
          end)
        end
      end
    end
  end
end
