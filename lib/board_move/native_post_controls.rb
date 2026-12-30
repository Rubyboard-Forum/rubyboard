module BoardMove
  # Read and write only the four portable post controls. The caller verifies
  # the exported selection. A native reply must point to a published post in
  # the same discussion, and requesting a signature cannot enable rendering.
  class NativePostControls
    BATCH = 250
    MAX_ID = 2**63 - 1
    INTEGER_TYPES = %w[tinyint smallint mediumint int bigint].freeze
    TEXT_TYPES = %w[char varchar tinytext text mediumtext longtext].freeze
    PHPBB = %w[phpbb30 phpbb31 phpbb32 phpbb33].freeze
    SMF = %w[smf20 smf21].freeze
    PHPBB_FIELDS = { "edit_locked" => "post_edit_locked", "counted" => "post_postcount", "show_signature" => "enable_sig" }.freeze
    MYBB_FIELDS = { "show_signature" => "includesig", "reply_to" => "replyto" }.freeze
    PORTABLE = (PHPBB_FIELDS.keys | MYBB_FIELDS.keys).freeze
    SAFE_FLAGS = { "edit_locked" => true, "counted" => false, "show_signature" => false }.freeze

    def initialize(db, engine, issue:)
      raise Invalid, "Unsupported native post controls profile" unless PHPBB.include?(engine) || SMF.include?(engine) || engine == "mybb18"
      @db, @engine, @issue = db, engine, issue
      @types = {}
    end

    # Physical signature columns are supported even though native writes
    # always leave them disabled. The portable layer stores any original true
    # value as evidence for a later verified return.
    def supported
      return @supported if defined?(@supported)
      @supported = native_fields.keys.select { |key| integer_column?(post_table, native_fields.fetch(key)) }.freeze
    end

    def read(ids)
      controls = supported
      result = {}
      ids.each_slice(BATCH) do |page|
        unless page.all? { |id| id?(id) }
          raise Invalid, "Invalid native post identifier"
        end
        entries = select_posts(page.uniq, controls)
        parents = {}
        if controls.include?("reply_to")
          references = entries.values.filter_map do |entry|
            target = entry[:fields]["reply_to"]
            target if id?(target)
          end.uniq - entries.keys
          parents = select_posts(references, []) unless references.empty?
          parents.merge!(entries)
        end
        entries.each do |id, entry|
          settings = { "topic" => entry.fetch(:topic) }
          entry.fetch(:fields).each do |key, value|
            if key == "reply_to"
              settings[key] = safe_reply(id, value, entry, parents, source_id: id)
            else
              if [0, 1].include?(value) && value.is_a?(Integer)
                settings[key] = value == 1
              else
                settings[key] = SAFE_FLAGS.fetch(key)
                warn(id, "Malformed native post flag; safest value retained")
              end
            end
          end
          result[id] = settings
        end
        (page.uniq - entries.keys).each { |id| warn(id, "Native post controls unavailable on an excluded or unverifiable post") }
      end
      result
    end

    # The caller owns the write transaction and passes newly allocated
    # published IDs. Validate the row again under lock before changing only
    # the supported fields, including a same-topic published MyBB parent.
    def write(id, settings, source_id:)
      unless id?(id) && id?(source_id) && settings.is_a?(Hash) && settings.all? { |key, value| portable_setting?(key, value) }
        raise Invalid, "Invalid portable post controls"
      end
      keys = supported & settings.keys
      unless keys.empty? || publication.nil?
        @transactional ||= @db.require_transactional!(publication.fetch(:tables))
      end
      entries = select_posts([id], [], lock: !keys.empty?)
      entry = entries[id]
      unless entry
        warn(source_id, "Native destination post unavailable or not published")
        return false
      end
      changes = keys.to_h do |key|
        value = settings.fetch(key)
        native = if key == "reply_to"
          parents = id?(value) && value != id ? select_posts([value], [], lock: true) : {}
          safe_reply(id, value, entry, parents, source_id: source_id)
        elsif key == "show_signature"
          warn(source_id, "Native post signature left disabled; original setting requires protected return") if value
          0
        else
          value ? 1 : 0
        end
        [native_fields.fetch(key), native]
      end
      @db.update(post_table, publication.fetch(:id), id, changes) unless changes.empty?
      true
    end

    private

    def phpbb? = PHPBB.include?(@engine)
    def smf? = SMF.include?(@engine)
    def post_table = smf? ? "messages" : "posts"
    def native_fields = phpbb? ? PHPBB_FIELDS : @engine == "mybb18" ? MYBB_FIELDS : {}
    def warn(id, reason) = @issue.call("post_control", id, reason)
    def id?(value) = value.is_a?(Integer) && value.between?(1, MAX_ID)

    def portable_setting?(key, value)
      return false unless key.is_a?(String) && PORTABLE.include?(key)
      key == "reply_to" ? (id?(value) || (value.is_a?(Integer) && value == 0)) : [true, false].include?(value)
    end

    def safe_reply(id, target, entry, parents, source_id:)
      return 0 if target.is_a?(Integer) && target == 0
      opener = entry[:opener]
      parent = parents[target] if id?(target)
      if parent && target != id && id?(opener) && opener != id && parent.values_at(:topic, :forum) == entry.values_at(:topic, :forum)
        return target
      end
      warn(source_id, "Invalid or unavailable native reply parent; no reply link retained")
      0
    end

    def select_posts(ids, controls, lock: false)
      scope = publication
      return {} if ids.empty? || scope.nil?
      fields = scope.values_at(:id, :topic, :forum).map { |name| "p.#{name}" }
      fields << scope.fetch(:opener, "NULL")
      fields.concat(controls.map { |key| "p.#{native_fields.fetch(key)}" })
      rows = @db.query(<<~SQL).rows
        SELECT #{fields.join(',')} FROM {prefix}#{post_table} p
        #{scope.fetch(:join)}
        WHERE p.#{scope.fetch(:id)} IN (#{ids.join(',')}) AND #{scope.fetch(:where)}
        ORDER BY p.#{scope.fetch(:id)} #{"FOR UPDATE" if lock}
      SQL
      rows.group_by(&:first).filter_map do |id, matches|
        next unless matches.one? && ids.include?(id)
        _, topic, forum, opener, *values = matches.first
        next unless id?(id) && id?(topic) && (id?(forum) || (@engine == "phpbb30" && forum.is_a?(Integer) && forum == 0))
        [id, { topic: topic, forum: forum, opener: opener, fields: controls.zip(values).to_h }]
      end.to_h
    end

    def publication
      return @publication if defined?(@publication)
      @publication = if phpbb?
        phpbb_scope
      elsif smf?
        smf_scope
      else
        mybb_scope
      end
    end

    def phpbb_scope
      state = @engine == "phpbb30" ? "approved" : "visibility"
      return unless integer_columns?("posts", %W[post_id topic_id forum_id post_#{state}]) &&
        integer_columns?("topics", %W[topic_id forum_id topic_moved_id topic_type topic_#{state}]) &&
        integer_columns?("forums", %w[forum_id forum_type])
      global = @engine == "phpbb30" ? "OR (p.forum_id=0 AND t.topic_type=3)" : ""
      {
        id: "post_id", topic: "topic_id", forum: "forum_id", tables: %w[posts topics forums],
        join: "JOIN {prefix}topics t ON t.topic_id=p.topic_id AND t.forum_id=p.forum_id LEFT JOIN {prefix}forums f ON f.forum_id=p.forum_id",
        where: "p.post_#{state}=1 AND t.topic_#{state}=1 AND t.topic_moved_id=0 AND (f.forum_type=1 #{global})"
      }
    end

    def smf_scope
      legacy = @engine == "smf20"
      return unless integer_columns?("messages", %w[id_msg id_topic id_board approved]) &&
        integer_columns?("topics", %w[id_topic id_board id_first_msg approved] + (legacy ? [] : ["id_redirect_topic"])) &&
        integer_columns?("boards", ["id_board"]) && text_column?("boards", "redirect") &&
        (!legacy || text_column?("messages", "icon"))
      recycle = recycle_board
      return if recycle.nil?
      redirect = legacy ? "first.icon<>'moved'" : "t.id_redirect_topic=0"
      {
        id: "id_msg", topic: "id_topic", forum: "id_board", tables: %w[messages topics boards],
        join: "JOIN {prefix}topics t ON t.id_topic=p.id_topic AND t.id_board=p.id_board JOIN {prefix}messages first ON first.id_msg=t.id_first_msg AND first.id_topic=t.id_topic AND first.id_board=t.id_board JOIN {prefix}boards b ON b.id_board=p.id_board",
        where: "p.approved=1 AND t.approved=1 AND first.approved=1 AND b.redirect='' AND b.id_board<>#{recycle} AND #{redirect}"
      }
    end

    def mybb_scope
      return unless integer_columns?("posts", %w[pid tid fid visible]) &&
        integer_columns?("threads", %w[tid fid visible]) && text_column?("threads", "closed") &&
        integer_columns?("forums", ["fid"]) && text_column?("forums", "type") && text_column?("forums", "linkto")
      {
        id: "pid", topic: "tid", forum: "fid", opener: integer_column?("threads", "firstpost") ? "t.firstpost" : "NULL", tables: %w[posts threads forums],
        join: "JOIN {prefix}threads t ON t.tid=p.tid AND t.fid=p.fid JOIN {prefix}forums f ON f.fid=p.fid",
        where: "p.visible=1 AND t.visible=1 AND t.closed NOT LIKE 'moved|%' AND f.type='f' AND f.linkto=''"
      }
    end

    def recycle_board
      return 0 unless @db.table_names.include?("settings")
      return unless text_column?("settings", "variable") && text_column?("settings", "value")
      rows = @db.query("SELECT variable,value FROM {prefix}settings WHERE BINARY variable IN ('recycle_board','recycle_enable') LIMIT 3").rows
      settings = rows.to_h
      return unless settings.size == rows.size
      board = settings["recycle_board"].to_s
      return 0 if ["", "0"].include?(board) && ["", "0"].include?(settings["recycle_enable"].to_s)
      board.to_i if /\A[1-9]\d{0,9}\z/.match?(board)
    end

    def types(table)
      @types[table] ||= if @db.table_names.include?(table)
        @db.query(<<~SQL).rows.to_h
          SELECT column_name,data_type FROM information_schema.columns
          WHERE table_schema=DATABASE() AND table_name='{prefix}#{table}'
        SQL
      else
        {}
      end
    end

    def integer_column?(table, name) = INTEGER_TYPES.include?(types(table)[name])
    def text_column?(table, name) = TEXT_TYPES.include?(types(table)[name])
    def integer_columns?(table, names) = names.all? { |name| integer_column?(table, name) }
  end
end
