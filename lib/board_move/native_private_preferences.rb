require "json"
require "set"
require_relative "native_contacts"
require_relative "native_discussion_links"
require_relative "native_member_fingerprints"

module BoardMove
  # Unsupported actions must never become subscriptions, grants or active
  # filters on the PHP board. Only the encrypted history can carry them.
  class NativePrivatePreferences
    PAGE = 250
    MAX_SEARCHES = 20
    PEERS = %w[archive quiet block ignore].freeze
    NO_HISTORY = "Prepare protected history to retain unsupported private preferences"
    CHANGED = "Private preference omitted because its account or target changed or is no longer included"
    UNKNOWN = "Private preference omitted because the native ignore list could not be verified"

    def initialize(db, engine, issue:)
      raise Invalid, "Unknown private preference profile" unless ENGINES.include?(engine)
      @db, @engine, @issue = db, engine, issue
      @accounts = NativeMemberFingerprints.new(db, engine)
      @discussion = NativeDiscussionLinks.new(db, engine, issue: issue)
      @contacts = NativeContacts.new(db, engine)
      @pending = []
      @seen, @names = Set.new, {}
    end

    def any? = @pending.any?

    # A phpBB 3.0 watch or MyBB forum subscription can send email
    # after activation. There is no durable on-board-only mode for it.
    def mail_only?(row)
      case row["type"]
      when "follow" then row["kind"] == "subscription" && @engine == "phpbb30"
      when "preference" then row["kind"] == "watch" && %w[phpbb30 mybb18].include?(@engine)
      else false
      end
    end

    def add(row)
      return false unless unsupported?(row)
      validate!(row, @seen, @names)
      @pending << row
      true
    end

    def apply(history, accounts:, topics:, forums:)
      @pending.each_slice(PAGE) do |page|
        mapped = page.map { |row| remap(row, accounts, topics, forums) }
        ignored = native_ignores(mapped)
        bindings = fingerprints(mapped) if history.prepared?
        mapped.each_with_index do |row, index|
          source = page[index].fetch("member")
          next if native_ignore?(ignored, row, source)
          unless history.prepared?
            @issue.call("private_preference", source, NO_HISTORY)
            next
          end
          identity = identity_for(row, bindings)
          unless identity
            @issue.call("private_preference", source, CHANGED)
            next
          end
          history.save_preference(row.fetch("member"), **identity, original: JSON.generate(row))
        end
      end
    end

    def export(package, saved:, members:, topics:, forums:)
      seen, names = Set.new, {}
      saved.each_slice(PAGE) do |page|
        pairs = page.filter_map do |entry|
          data = entry.fetch("data")
          row = JSON.parse(data.fetch("original"), max_nesting: 4, allow_duplicate_key: false)
          unless entry["kind"] == "private_preference" && entry["engine"] == @engine &&
              row.is_a?(Hash) && row["member"] == entry["member"] && unsupported?(row)
            raise Invalid, "Mismatched protected preference"
          end
          validate!(row, seen, names)
          unless included?(row, members, topics, forums)
            @issue.call("private_preference", row["member"], CHANGED)
            next
          end
          [row, data]
        end
        mapped = pairs.map(&:first)
        live = native_watches(mapped)
        ignored = native_ignores(mapped)
        bindings = fingerprints(mapped)
        pairs.each do |row, data|
          identity = identity_for(row, bindings)
          unless identity && identity.all? { |key, signature| signature == data.fetch(key.to_s) }
            @issue.call("private_preference", row["member"], CHANGED)
            next
          end
          next if live.include?([row["kind"], row["member"], row["topic"] || row["forum"]])
          next if native_ignore?(ignored, row, row["member"])
          package.add(row.fetch("type"), **row.except("type"))
        end
      end
    rescue JSON::ParserError, KeyError, TypeError
      raise Invalid, "Unreadable protected preference"
    end

    private

    def phpbb? = @engine.start_with?("phpbb")
    def smf? = @engine.start_with?("smf")
    def id?(id) = id.is_a?(Integer) && id.between?(1, 2**63 - 1)

    def unsupported?(row)
      return true if mail_only?(row)
      case row["type"]
      when "saved_search" then true
      when "follow" then row["kind"] == "bookmark" && !phpbb?
      when "preference"
        case row["kind"]
        when "archive", "quiet" then true
        when "mute" then !smf?
        when "block" then phpbb?
        when "ignore" then smf?
        end
      end
    end

    def validate!(row, seen, names)
      owner = row["member"]
      if row["type"] == "saved_search"
        require_relative "search_record"
        SearchRecord.validate!(row)
        list = names[owner] ||= []
        raise Invalid, "Invalid saved search list" if list.size >= MAX_SEARCHES || list.any? { |name| name.casecmp?(row["name"]) }
        list << row.fetch("name")
        return
      end
      key = case row["kind"]
      when "bookmark", "subscription" then "topic"
      when "mute", "watch" then "forum"
      when *PEERS then "peer"
      end
      target = row[key]
      unless row.size == 4 && id?(owner) && id?(target) && (key != "peer" || owner != target) &&
          seen.add?([owner, row["kind"], target])
        raise Invalid, "Invalid or duplicate private preference"
      end
    end

    def remap(row, accounts, topics, forums)
      mapped = row.dup
      %w[member peer author_id].each do |key|
        next unless row.key?(key)
        id = row.fetch(key)
        raise Invalid, "Guest private preference" if accounts.guest?("author" => id)
        mapped[key] = accounts.ids.fetch(id)
      end
      mapped["topic"] = topics.fetch(row["topic"]) if row["topic"]
      mapped["forum"] = forums.fetch(row["forum"]) if row["forum"] && !row["forum"].zero?
      mapped
    rescue KeyError
      raise Invalid, "Unknown private preference reference"
    end

    def included?(row, members, topics, forums)
      [row["member"], row["peer"], row["author_id"]].compact.all? { |id| members.include?(id) } &&
        (!row["forum"] || row["forum"].zero? || forums.include?(row["forum"])) &&
        (!row["topic"] || topics.include?(row["topic"]))
    end

    def fingerprints(rows)
      members = rows.flat_map { |row| row.values_at("member", "peer", "author_id") }.compact.uniq
      result = { "member" => @accounts.fetch(members) }
      %w[forum topic].each do |kind|
        ids = rows.filter_map { |row| row[kind] }.reject(&:zero?).uniq
        result[kind] = @discussion.identities(kind, ids).transform_values(&:first) if ids.any?
      end
      result
    end

    def identity_for(row, signatures)
      owner = signatures["member"][row["member"]]
      author = signatures["member"][row["author_id"]] if row.key?("author_id")
      return unless owner && (!row.key?("author_id") || author)
      if row["peer"]
        target = signatures["member"][row["peer"]]
        return unless target
      elsif row["topic"]
        target = signatures["topic"][row["topic"]]
        return unless target
      elsif row["forum"] && !row["forum"].zero?
        target = signatures["forum"][row["forum"]]
        return unless target
      end
      { owner: owner, target: target, author: author }
    end

    # A member may have started a native subscription after the move.
    # The export already carries that relationship. Never emit a second copy.
    def native_watches(rows)
      live = Set.new
      rows.select { |row| mail_only?(row) }.group_by { |row| row["kind"] }.each do |kind, records|
        table, owner, target = if kind == "subscription"
          %w[topics_watch user_id topic_id]
        elsif phpbb?
          %w[forums_watch user_id forum_id]
        else
          %w[forumsubscriptions uid fid]
        end
        next unless @db.table_names.include?(table)
        keys = records.map { |r| "(#{r["member"]},#{r["topic"] || r["forum"]})" }
        sql = "SELECT DISTINCT #{owner},#{target} FROM {prefix}#{table} WHERE (#{owner},#{target}) IN (#{keys.join(',')})"
        @db.query(sql).rows.each { |member, id| live.add([kind, member, id]) }
      end
      live
    end

    # SMF may already replay a PM block as a post ignore. Check both the
    # site flags used by NativePreferences and each owner's current list.
    def native_ignores(rows)
      owners = rows.filter_map { |row| row["member"] if row["kind"] == "ignore" }.to_set
      return if owners.empty? || !@db.table_names.include?("settings")
      settings = @db.query(<<~SQL).rows
        SELECT variable,value FROM {prefix}settings
        WHERE variable IN ('enable_buddylist','posts_apply_ignore_list') LIMIT 3
      SQL
      return unless settings.size == 2 && settings.to_h.values_at("enable_buddylist", "posts_apply_ignore_list") == %w[1 1]
      @contacts.ignored_pairs(owners: owners)
    end

    def native_ignore?(lists, row, owner)
      return false unless lists && row["kind"] == "ignore"
      peers = lists[row["member"]]
      @issue.call("private_preference", owner, UNKNOWN) unless peers
      !peers || peers.include?(row["peer"])
    end
  end
end
