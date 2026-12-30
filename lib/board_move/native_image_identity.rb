require "digest"
require "json"
require "set"

module BoardMove
  # Bind an encrypted image original to the exact native upload made by
  # the bridge. The caller separately verifies the rendered JPEG bytes and
  # determines which posts/accounts are included in the private return.
  class NativeImageIdentity
    BATCH = 500
    SlotIndex = Struct.new(:counts, :owners, :cursor, :loaded, keyword_init: true)

    def initialize(db, engine, mode: :live)
      raise Invalid, "Unknown native image profile" unless ENGINES.include?(engine)
      raise Invalid, "Unknown native image identity mode" unless %i[live read write].include?(mode)
      @db, @engine = db, engine
      @mode = mode
      @columns = {}
      @slot_indexes, @slot_keys = {}, {}
    end

    def fingerprint(kind:, id:, owner:)
      return unless %w[image avatar].include?(kind) && valid_id?(id) && valid_id?(owner)
      identity = if kind == "image"
        image(id, owner)
      elsif id == owner
        avatar(owner)
      end
      Digest::SHA256.hexdigest(JSON.generate([@engine, kind, id, owner, identity])) if identity
    rescue Invalid, ArgumentError, JSON::GeneratorError
      nil
    end

    # File details also bind to the displayed label and the raw native
    # comment. Keep the existing image-original fingerprint unchanged.
    def file_fingerprint(kind:, id:, post:)
      return unless %w[image attachment].include?(kind) && valid_id?(id) && valid_id?(post)
      identity = image(id, post, binary: kind == "attachment")
      return unless identity
      columns, key = if phpbb?
        ["real_filename,attach_comment", "attach_id"]
      elsif smf?
        ["filename", "id_attach"]
      else
        ["filename", "aid"]
      end
      return unless has_columns?("attachments", columns.split(","))
      rows = @db.query("SELECT #{columns} FROM {prefix}attachments WHERE #{key}=#{id}").rows
      return unless rows.one? && rows.first.all? { |s| text?(s) }
      Digest::SHA256.hexdigest(JSON.generate([@engine, kind, id, post, identity, rows.first]))
    rescue Invalid, ArgumentError, JSON::GeneratorError
      nil
    end

    private

    def phpbb? = @engine.start_with?("phpbb")
    def smf? = @engine.start_with?("smf")
    def guest = phpbb? ? 1 : 0
    def valid_id?(id) = id.is_a?(Integer) && id.between?(1, 2**63 - 1)
    def positive_size?(size) = size.is_a?(Integer) && size.positive?
    def time?(stamp) = stamp.is_a?(Integer) && stamp.between?(0, 4_294_967_295)
    def text?(value) = value.is_a?(String) && value.valid_encoding? && !value.include?("\0")

    def image(id, post, binary: false)
      author = post_identity(post)
      return unless author
      member = author.first
      attachment = if phpbb?
        phpbb_image(id, post, member, binary)
      elsif smf?
        smf_image(id, post, binary)
      else
        mybb_image(id, post, member, binary)
      end
      [author, attachment] if attachment
    end

    # The post's stable identity is independent of text, edit state,
    # topic number or board number. Require the current post and topic
    # to be eligible for ordinary discussion export before binding them.
    def post_identity(post)
      row = if phpbb?
        phpbb_post(post)
      elsif smf?
        smf_post(post)
      else
        mybb_post(post)
      end
      return unless row
      member, stamp, name = row
      return unless time?(stamp)
      if member == guest
        return unless text?(name)
        [member, stamp, name]
      elsif valid_id?(member) && (account = member_identity(member))
        [member, stamp, account]
      end
    end

    def phpbb_post(post)
      state = @engine == "phpbb30" ? "approved" : "visibility"
      return unless has_columns?("posts", %W[post_id poster_id post_time post_username topic_id forum_id post_#{state}]) &&
        has_columns?("topics", %W[topic_id forum_id topic_moved_id topic_type topic_#{state}]) && has_columns?("forums", %w[forum_id forum_type])
      global = @engine == "phpbb30" ? "OR (p.forum_id=0 AND t.topic_type=3)" : ""
      rows = @db.query(<<~SQL).rows
        SELECT p.poster_id,p.post_time,p.post_username FROM {prefix}posts p
        JOIN {prefix}topics t ON t.topic_id=p.topic_id AND t.forum_id=p.forum_id
        LEFT JOIN {prefix}forums f ON f.forum_id=p.forum_id
        WHERE p.post_id=#{post} AND p.post_#{state}=1 AND t.topic_#{state}=1 AND t.topic_moved_id=0
          AND (f.forum_type=1 #{global})
      SQL
      rows.first if rows.one?
    end

    def smf_post(post)
      redirect_column = @engine == "smf20" ? "icon" : "id_redirect_topic"
      return unless has_columns?("messages", %w[id_msg id_topic id_board id_member poster_time poster_name approved icon]) &&
        has_columns?("topics", %w[id_topic id_board id_first_msg approved] + (@engine == "smf21" ? [redirect_column] : [])) &&
        has_columns?("boards", %w[id_board redirect])
      recycle = recycle_board
      return if recycle.nil?
      redirect = @engine == "smf20" ? "first.icon<>'moved'" : "t.id_redirect_topic=0"
      rows = @db.query(<<~SQL).rows
        SELECT p.id_member,p.poster_time,p.poster_name FROM {prefix}messages p
        JOIN {prefix}topics t ON t.id_topic=p.id_topic AND t.id_board=p.id_board
        JOIN {prefix}messages first ON first.id_msg=t.id_first_msg AND first.id_topic=t.id_topic AND first.id_board=t.id_board
        JOIN {prefix}boards b ON b.id_board=p.id_board
        WHERE p.id_msg=#{post} AND p.approved=1 AND t.approved=1 AND first.approved=1
          AND b.redirect='' AND b.id_board<>#{recycle} AND #{redirect}
      SQL
      rows.first if rows.one?
    end

    def mybb_post(post)
      return unless has_columns?("posts", %w[pid tid fid uid dateline username visible]) &&
        has_columns?("threads", %w[tid fid visible closed]) && has_columns?("forums", %w[fid type linkto])
      rows = @db.query(<<~SQL).rows
        SELECT p.uid,p.dateline,p.username FROM {prefix}posts p
        JOIN {prefix}threads t ON t.tid=p.tid AND t.fid=p.fid
        JOIN {prefix}forums f ON f.fid=p.fid
        WHERE p.pid=#{post} AND p.visible=1 AND t.visible=1 AND t.closed NOT LIKE 'moved|%'
          AND f.type='f' AND f.linkto=''
      SQL
      rows.first if rows.one?
    end

    def member_identity(member)
      return if member == guest
      table, key, stamp, name = if phpbb?
        %w[users user_id user_regdate username]
      elsif smf?
        %w[members id_member date_registered member_name]
      else
        %w[users uid regdate username]
      end
      required = [key, stamp, name]
      required << "user_type" if phpbb?
      return unless has_columns?(table, required)
      condition = phpbb? ? "AND user_type<>2" : ""
      rows = @db.query("SELECT #{stamp},#{name} FROM {prefix}#{table} WHERE #{key}=#{member} #{condition}").rows
      return unless rows.one? && time?(rows.first[0]) && text?(rows.first[1])
      rows.first
    end

    def attachment_type?(binary, extension, mime)
      return extension == "jpg" && mime == "image/jpeg" unless binary
      mime == (@engine == "smf20" ? "" : "application/octet-stream") &&
        text?(extension) && /\A[a-z0-9]{1,8}\z/.match?(extension)
    end

    def phpbb_image(id, post, member, binary)
      required = %w[attach_id post_msg_id poster_id physical_filename filetime filesize extension mimetype is_orphan in_message]
      return unless has_columns?("attachments", required)
      rows = @db.query(<<~SQL).rows
        SELECT post_msg_id,poster_id,physical_filename,filetime,filesize,extension,mimetype FROM {prefix}attachments
        WHERE attach_id=#{id} AND is_orphan=0 AND in_message=0
      SQL
      return unless rows.one?
      actual_post, author, name, stamp, size, extension, mime = rows.first
      return unless actual_post == post && author == member && time?(stamp) && positive_size?(size) &&
        attachment_type?(binary, extension, mime) && text?(name) && /\A#{member}_[a-f0-9]{32}\z/.match?(name)
      rows.first if unique_slot?(:phpbb_attachment, "attachments", "attach_id", "LOWER(physical_filename)",
        "physical_filename<>''", name, id, append: true)
    end

    def smf_image(id, post, binary)
      return unless has_columns?("attachments", %w[id_attach id_msg id_member id_folder attachment_type file_hash fileext size mime_type approved])
      rows = @db.query(<<~SQL).rows
        SELECT id_msg,id_member,id_folder,file_hash,fileext,size,mime_type FROM {prefix}attachments
        WHERE id_attach=#{id} AND attachment_type=0 AND approved=1
      SQL
      return unless rows.one?
      actual_post, member, folder, hash, extension, size, mime = rows.first
      return unless actual_post == post && member == 0 && valid_id?(folder) && native_smf_hash?(hash) &&
        attachment_type?(binary, extension, mime) && positive_size?(size)
      rows.first
    end

    def mybb_image(id, post, member, binary)
      return unless has_columns?("attachments", %w[aid pid uid attachname filetype filesize dateuploaded visible])
      rows = @db.query(<<~SQL).rows
        SELECT pid,uid,attachname,dateuploaded,filesize,filetype FROM {prefix}attachments WHERE aid=#{id} AND visible=1
      SQL
      return unless rows.one?
      actual_post, author, name, stamp, size, mime = rows.first
      return unless actual_post == post && author == member && time?(stamp) && positive_size?(size) && mime == (binary ? "application/octet-stream" : "image/jpeg") &&
        text?(name) && /\Apost_#{member}_[a-f0-9]{32}\.attach\z/.match?(name)
      # An alternative directory spelling must not turn a single generated
      # physical name into two native records, including a draft attachment.
      rows.first if unique_slot?(:mybb_attachment, "attachments", "aid", "LOWER(SUBSTRING_INDEX(attachname,'/',-1))",
        "attachname<>''", name, id, append: true)
    end

    def avatar(member)
      account = member_identity(member)
      return unless account
      upload = if phpbb?
        phpbb_avatar(member)
      elsif smf?
        smf_avatar(member)
      else
        mybb_avatar(member)
      end
      [account, upload] if upload
    end

    def phpbb_avatar(member)
      return unless has_columns?("users", %w[user_id user_avatar user_avatar_type])
      type = @engine == "phpbb30" ? 1 : "avatar.driver.upload"
      rows = @db.query("SELECT user_avatar,user_avatar_type FROM {prefix}users WHERE user_id=#{member}").rows
      return unless rows.one?
      stored, driver = rows.first
      return unless driver == type && text?(stored) && /\A#{member}_[0-9]{1,10}\.jpg\z/.match?(stored)
      salt = setting("avatar_salt")
      return unless text?(salt) && /\A[A-Za-z0-9_-]{1,80}\z/.match?(salt)
      native_type = type.is_a?(Integer) ? type : "'#{type}'"
      condition = "user_avatar_type=#{native_type} AND LOWER(user_avatar) REGEXP '^[1-9][0-9]*(_[0-9]+)?[.]jpg$'"
      expression = "SUBSTRING_INDEX(SUBSTRING_INDEX(LOWER(user_avatar),'.',1),'_',1)"
      if unique_slot?(:phpbb_avatar, "users", "user_id", expression, condition, member.to_s, member, mutable: true)
        [stored, driver, "#{salt}_#{member}.jpg"]
      end
    end

    def smf_avatar(member)
      return unless has_columns?("members", %w[id_member avatar]) && has_columns?("attachments", %w[id_attach id_msg id_member id_folder
        attachment_type filename file_hash fileext size mime_type approved])
      return unless @db.query("SELECT avatar FROM {prefix}members WHERE id_member=#{member}").rows == [[""]]
      rows = @db.query(<<~SQL).rows
        SELECT id_attach,id_folder,attachment_type,filename,file_hash,fileext,size,mime_type,approved
        FROM {prefix}attachments WHERE id_msg=0 AND id_member=#{member} LIMIT 2
      SQL
      return unless rows.one?
      attach, folder, type, name, hash, extension, size, mime, approved = rows.first
      return unless valid_id?(attach) && valid_id?(folder) && [0, 1].include?(type) && approved == 1 &&
        extension == "jpg" && mime == "image/jpeg" && positive_size?(size) && native_smf_hash?(hash) &&
        text?(name) && /\Aavatar_#{member}_[a-f0-9]{16}\.jpg\z/.match?(name)
      if type == 1
        return unless unique_slot?(:smf_avatar, "attachments", "id_attach", "LOWER(filename)", "attachment_type=1", name, attach, append: true) &&
          unique_slot?(:smf_gallery, "members", "id_member", "LOWER(avatar)", "avatar<>''", name, nil)
        [attach, type, name, hash, size]
      else
        # A stock 2.0 non-custom avatar uses the attachment folder/hash
        # slot rather than the human filename. The filename remains the
        # generated token identifying this unique avatar row.
        [attach, type, folder, name, hash, size]
      end
    end

    def mybb_avatar(member)
      return unless has_columns?("users", %w[uid avatar avatartype])
      rows = @db.query("SELECT avatar,avatartype FROM {prefix}users WHERE uid=#{member}").rows
      return unless rows.one?
      name, type = rows.first
      return unless type == "upload" && text?(name)
      directory = setting("avataruploadpath")
      return unless text?(directory) && !directory.empty? && safe_relative?(directory)
      base = directory.sub(%r{/+$}, "")
      match = /\A#{Regexp.escape(base)}\/(avatar_#{member}_[a-f0-9]{16}\.jpg)\z/.match(name)
      return unless match
      # The avatar reader removes the native cache-busting query string.
      # Reject another account using that same generated upload name.
      expression = "LOWER(SUBSTRING_INDEX(SUBSTRING_INDEX(avatar,'?',1),'/',-1))"
      if unique_slot?(:mybb_avatar, "users", "uid", expression, "avatar<>''", match[1], member, mutable: true)
        [name, type]
      end
    end

    def safe_relative?(path)
      !path.start_with?("/") && !path.match?(/[\\:\x00?]/) && !path.split("/").include?("..")
    end

    def native_smf_hash?(hash) = text?(hash) && /\A[a-f0-9]{40}\z/.match?(hash)

    # Native filename columns frequently have no indexes. The default live
    # mode deliberately rechecks the table on every fingerprint. For an
    # authenticated read-only snapshot, group the matching slot names once.
    # The stopped destination writer can additionally use the append mode:
    # stock attachments are inserted with increasing IDs and newly mapped
    # account avatars are written once. Never reuse these indexes across
    # transactions or use them while independently editing native rows.
    def unique_slot?(category, table, column, expression, condition, name, owner, append: false, mutable: false)
      expression = "BINARY #{expression}"
      expected = owner ? 1 : 0
      if @mode == :live || (@mode == :write && !unique_slot_key?(table, column))
        rows = @db.query("SELECT #{column} FROM {prefix}#{table} WHERE #{condition} AND #{expression}='#{name}' LIMIT 2").rows
        return rows == (owner ? [[owner]] : [])
      end
      hash = Digest::SHA256.digest(name)
      if @mode == :read
        conflicts = @slot_indexes[category] ||= @db.query(<<~SQL).rows.filter_map { |(value)| Digest::SHA256.digest(value) if value.is_a?(String) }.to_set
          SELECT #{expression} AS slot FROM {prefix}#{table} WHERE #{condition}
          GROUP BY slot HAVING COUNT(*)>#{expected}
        SQL
        return !conflicts.include?(hash)
      end

      index = @slot_indexes[category] ||= SlotIndex.new(counts: Hash.new(0), owners: {}, loaded: false)
      unless index.loaded && !append
        scan_slots(index, table, column, expression, condition, mutable)
      end
      if mutable && owner && index.owners[owner] != hash
        previous = index.owners[owner]
        index.counts[previous] -= 1 if previous
        index.owners[owner] = hash
        index.counts[hash] += 1
      end
      index.counts[hash] == expected
    end

    def scan_slots(index, table, column, expression, condition, mutable)
      loop do
        cursor = index.cursor.nil? ? "" : "AND #{column}>#{Integer(index.cursor)}"
        rows = @db.query(<<~SQL).rows
          SELECT #{column},#{expression} FROM {prefix}#{table} WHERE #{condition} #{cursor}
          ORDER BY #{column} LIMIT #{BATCH}
        SQL
        break if rows.empty?
        rows.each do |id, name|
          next unless name.is_a?(String)
          hash = Digest::SHA256.digest(name)
          index.counts[hash] += 1
          index.owners[id] = hash if mutable
        end
        index.cursor = rows.last.first
        break if rows.size < BATCH
      end
      index.loaded = true
    end

    def unique_slot_key?(table, column)
      @slot_keys.fetch([table, column]) do
        @slot_keys[[table, column]] = @db.query(<<~SQL).rows.any?
          SELECT index_name FROM information_schema.statistics
          WHERE table_schema=DATABASE() AND table_name='{prefix}#{table}' AND non_unique=0
          GROUP BY index_name HAVING COUNT(*)=1 AND MAX(column_name)='#{column}' LIMIT 1
        SQL
      end
    end

    def recycle_board
      return 0 unless @db.table_names.include?("settings")
      return unless has_columns?("settings", %w[variable value])
      rows = @db.query("SELECT variable,value FROM {prefix}settings WHERE variable IN ('recycle_board','recycle_enable') LIMIT 3").rows
      settings = rows.to_h
      return unless settings.size == rows.size
      board = settings["recycle_board"].to_s
      return 0 if ["", "0"].include?(board) && ["", "0"].include?(settings["recycle_enable"].to_s)
      board.to_i if /\A[1-9]\d{0,9}\z/.match?(board)
    end

    def setting(key)
      table, name, value = phpbb? ? %w[config config_name config_value] : %w[settings name value]
      return unless has_columns?(table, [name, value])
      rows = @db.query("SELECT #{value} FROM {prefix}#{table} WHERE #{name}='#{key}' LIMIT 2").rows
      rows.dig(0, 0) if rows.one?
    end

    def has_columns?(table, expected)
      @columns[table] ||= @db.query(<<~SQL).rows.flatten
        SELECT column_name FROM information_schema.columns WHERE table_schema=DATABASE() AND table_name='{prefix}#{table}'
      SQL
      (expected - @columns[table]).empty?
    end
  end
end
