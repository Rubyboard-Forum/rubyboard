require_relative "native_post_identity"

module BoardMove
  # SMF has a single slot for the opening post and its topic. Keep the
  # distinction privately, including an intentional absence on either side.
  class SmfIconLinks
    def initialize(db, engine, issue:)
      @db, @engine, @issue = db, engine, issue
      @requested, @originals = {}, {}
    end

    def request(post, topic, kind, icon)
      pair = @requested[post] ||= { "topic" => topic, "topic_icon" => nil, "post_icon" => nil }
      raise Invalid, "Conflicting opening post" unless pair["topic"] == topic
      pair["#{kind}_icon"] = icon
    end

    def save(history, entries)
      @requested.delete_if { |_, pair| pair["topic_icon"] == pair["post_icon"] }
      return if @requested.empty?
      warn(0, "SMF displays one shared icon on a topic and its first post")
      unless history.prepared?
        return warn(0, "Keep the original transfer for the separate icon assignments")
      end
      @requested.each_slice(250) do |page|
        lookup(page.map(&:first))
        page.each do |post, pair|
          topic = pair.fetch("topic")
          data = pair.except("topic")
          digest = baseline(entries, post, topic, data)
          raise Invalid, "Cannot verify the shared SMF icon" unless digest
          history.save_icon_pair(post, topic, data.merge("baseline" => digest))
        end
      end
    end

    def recover(history, entries, posts:, topics:)
      history.icon_pairs.each_slice(250) do |page|
        lookup(page.map { |row| row.fetch("post") })
        page.each do |row|
          post, topic, data = row.values_at("post", "topic", "data")
          unless posts.include?(post) && topics.include?(topic) &&
              baseline(entries, post, topic, data) == data.fetch("baseline")
            warn(post, "Opening post or icon changed. Kept the current SMF assignment")
            next
          end
          displayed = data["post_icon"] || data["topic_icon"]
          { "post" => post, "topic" => topic }.each do |kind, id|
            key = [kind, id]
            raise Invalid, "Duplicate SMF icon history" if @originals.key?(key)
            @originals[key] = [displayed, data.fetch("#{kind}_icon")]
          end
        end
      end
    end

    def original(kind, id, actual)
      pair = @originals[[kind, id]]
      pair && pair.first == actual ? pair.last : actual
    end

    private

    def warn(post, reason) = @issue.call("artwork", post, reason)

    def lookup(ids)
      raise Invalid, "Invalid opening message" unless ids.all? { |id| ArtworkRecord.id?(id) }
      @identity = NativePostIdentity.new(@db, @engine).prime(ids)
      @openers = @db.query(<<~SQL).rows.group_by(&:first)
        SELECT m.id_msg,m.id_topic,m.id_board,m.icon FROM {prefix}messages m
        JOIN {prefix}topics t ON t.id_topic=m.id_topic AND t.id_first_msg=m.id_msg AND t.id_board=m.id_board
        WHERE m.id_msg IN (#{ids.join(',')})
      SQL
    end

    def baseline(entries, post, topic, data)
      rows = @openers[post]
      return unless rows&.one? && rows.first[1] == topic
      owner = @identity.capture(post)
      return unless owner
      board, slug = rows.first.last(2)
      icons = data.values_at("post_icon", "topic_icon").compact.map do |id|
        entry = entries[["icon", id]]
        return unless entry && [0, board].include?(entry.fields["forum"])
        entry
      end
      return unless File.basename(icons.first.path, ".*") == slug
      Digest::SHA256.hexdigest(JSON.generate([rows.first, owner, icons.map(&:signature)]))
    end
  end
end
