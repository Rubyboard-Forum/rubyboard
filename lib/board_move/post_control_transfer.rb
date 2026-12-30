require_relative "post_controls"
require_relative "native_post_controls"
require_relative "native_post_identity"

module BoardMove
  # The PHP engines expose different pieces of the same four settings.
  # Save the values actually written beside the originals so a subsequent
  # moderator change takes precedence, one field at a time.
  class PostControlTransfer
    KIND = PostControls::KIND
    TABLE = "post_controls".freeze
    DEFAULTS = PostControls::DEFAULTS
    BATCH = 125

    def self.validate!(row)
      post = row["post"]
      data = row["data"]
      unless row["kind"] == KIND && ENGINES.include?(row["engine"]) && row["table"] == TABLE &&
          HistoryRecord.id?(post) && post == row["id"] && row["original"] == { "post" => post } &&
          row.slice(*HistoryRecord::LINKS) == row["original"] && row["time"] == 0 && !row.key?("expires") &&
          data.is_a?(Hash) && PostControls.settings?(data.slice(*DEFAULTS.keys)) && data["reply_to"] != post
        raise Invalid, "Invalid protected post controls"
      end
      digests = data["reply_to"].positive? ? %w[identity parent_identity] : %w[identity]
      unless data.keys.sort == (DEFAULTS.keys + digests + ["written"]).sort &&
          digests.all? { |key| data[key].is_a?(String) && /\A[0-9a-f]{64}\z/.match?(data[key]) } &&
          data["written"].is_a?(String) && data["written"].bytesize.between?(2, 256)
        raise Invalid, "Invalid protected post identity"
      end
      allowed = case row.fetch("engine")
      when *NativePostControls::PHPBB then NativePostControls::PHPBB_FIELDS.keys
      when "mybb18" then NativePostControls::MYBB_FIELDS.keys
      else []
      end
      written = JSON.parse(data["written"], allow_duplicate_key: false)
      unless written.is_a?(Hash) && (written.keys - allowed).empty? &&
          written.all? { |key, value| value.eql?(key == "show_signature" ? false : data[key]) ||
            (key == "reply_to" && value.eql?(0)) }
        raise Invalid, "Invalid native post settings"
      end
      row
    rescue JSON::ParserError
      raise Invalid, "Unreadable native post settings"
    end

    def initialize(db, engine, issue:)
      @issue = issue
      @native = NativePostControls.new(db, engine, issue: issue)
      @identity = NativePostIdentity.new(db, engine)
      @approval = Digest::SHA256.new
    end

    def approval_input = @approval.hexdigest
    def counted?(fields) = fields["counted"] || !@native.supported.include?("counted")

    def apply(records, posts, history)
      return if records.empty?
      @approval.update(JSON.generate([@native.supported, !!history.prepared?]))
      unless history.prepared?
        @issue.call(KIND, 0, "Only native controls will survive. Prepare protected history for unsupported settings and original signature choices")
      end
      records.each_slice(BATCH) do |page|
        batch = page.to_h do |source, fields|
          parent = fields.fetch("reply_to")
          [posts.fetch(source), [source, fields.merge("reply_to" => parent.zero? ? 0 : posts.fetch(parent))]]
        end
        write_page(batch, history)
      end
    end

    def export(package, posts, saved)
      settings = {}
      topics = {}
      posts.each_slice(BATCH) do |ids|
        native = @native.read(ids)
        protected = saved.slice(*ids).compact
        identities = identities_for(protected)
        ids.each do |post|
          row = native[post]
          next unless row
          topics[post] = row.fetch("topic")
          settings[post] = recover(post, row.except("topic"), protected[post], identities)
        end
      end
      prune_links(settings, topics)
      settings.each { |post, fields| package.add(KIND, post: post, **fields) }
    end

    private

    def identities_for(settings)
      return {} if settings.empty?
      parents = settings.values.filter_map { |fields| fields.fetch("reply_to").nonzero? }
      @identity.capture_many(settings.keys + parents)
    end

    def write_page(batch, history)
      existing = @native.read(batch.keys)
      changed = false
      batch.each do |id, (source, fields)|
        intended = fields.merge("show_signature" => false).slice(*@native.supported)
        next if existing.fetch(id, {}).except("topic") == intended
        unless @native.write(id, intended, source_id: source)
          raise Invalid, "Could not apply individual post settings"
        end
        changed = true
      end
      actual = changed ? @native.read(batch.keys) : existing
      identities = history.prepared? ? identities_for(batch.transform_values(&:last)) : {}
      batch.each do |id, (source, fields)|
        written = actual.fetch(id) { raise Invalid, "Missing published post during control verification" }.except("topic")
        intended = fields.merge("show_signature" => false).slice(*@native.supported)
        # MyBB cannot link a thread opener to a later reply.
        if written["reply_to"] == 0 && intended["reply_to"]&.positive?
          intended["reply_to"] = 0
        end
        raise Invalid, "Post settings changed during transfer" unless written == intended
        parent = fields.fetch("reply_to")
        verified = !!(identities[id] && (parent.zero? || identities[parent]))
        @approval.update(JSON.generate([source, verified, written["reply_to"].to_i.positive?]))
        next unless history.prepared?
        unless verified
          @issue.call(KIND, source, "Post or parent identity unavailable. Only native settings will return")
          next
        end
        data = fields.merge("identity" => identities.fetch(id), "written" => JSON.generate(written))
        data["parent_identity"] = identities.fetch(parent) if parent.positive?
        history.save_post_control(id, data)
      end
    end

    def recover(post, current, data, identities)
      values = DEFAULTS.merge(current)
      return values unless data
      unless identities.fetch(post, nil) == data.fetch("identity")
        @issue.call(KIND, post, "Post identity changed. Keeping current native settings only")
        return values
      end
      written = JSON.parse(data.fetch("written"))
      DEFAULTS.each_key do |key|
        # If a column appeared or disappeared, the old baseline cannot
        # describe it. Use the current setting or its portable default.
        next unless current.fetch(key, nil) == written.fetch(key, nil)
        values[key] = data.fetch(key)
      end
      parent = values.fetch("reply_to")
      if parent.positive? && parent == data["reply_to"] && identities[parent] != data["parent_identity"]
        @issue.call(KIND, post, "Original reply parent no longer matches")
        values["reply_to"] = 0
      end
      values
    end

    def prune_links(settings, topics)
      parents = {}
      settings.each do |post, fields|
        parent = fields.fetch("reply_to")
        next if parent.zero?
        if topics.fetch(post) == topics[parent]
          parents[post] = parent
        else
          fields["reply_to"] = 0
          @issue.call(KIND, post, "Reply parent outside the published discussion")
        end
      end
      PostControls.cycles(parents) do |loop_ids|
        loop_ids.each do |id|
          settings.fetch(id)["reply_to"] = 0
          @issue.call(KIND, id, "Circular reply link removed")
        end
      end
    end
  end
end
