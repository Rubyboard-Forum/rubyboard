module BoardMove
  # The reference belongs to this discussion, even if a different topic
  # contains a post with the same author, date and body. Zero means no parent.
  class PostControls
    KIND = "post_control".freeze
    FLAGS = %w[edit_locked counted show_signature].freeze
    DEFAULTS = { "edit_locked" => false, "counted" => true, "show_signature" => true, "reply_to" => 0 }.freeze
    KEYS = (DEFAULTS.keys + %w[type post]).sort.freeze
    attr_reader :records

    def initialize
      @records = {}
    end

    def self.settings?(values)
      values.is_a?(Hash) && values.keys.sort == DEFAULTS.keys.sort &&
        FLAGS.all? { |key| [true, false].include?(values[key]) } &&
        (values["reply_to"].eql?(0) || HistoryRecord.id?(values["reply_to"]))
    end

    def add(row)
      id = row.fetch("post", nil)
      fields = row.slice(*DEFAULTS.keys)
      unless row.keys.sort == KEYS && row["type"] == KIND && HistoryRecord.id?(id) &&
          self.class.settings?(fields) && fields["reply_to"] != id
        raise Invalid, "Invalid individual post controls"
      end
      raise Invalid, "Repeated controls for a post" if @records.key?(id)
      @records[id] = fields.freeze
    end

    def flags(id) = @records.fetch(id, DEFAULTS).slice(*FLAGS)

    # Work in linear time even when a long conversation forms a single
    # chain. Only the links in a loop are invalid, not replies to that loop.
    def self.cycles(parents)
      done = {}
      parents.each_key do |start|
        path = {}
        node = start
        while node && !done[node] && !path.key?(node)
          path[node] = path.size
          node = parents[node]
        end
        yield path.keys.drop(path.fetch(node)) if path.key?(node)
        path.each_key { |id| done[id] = true }
      end
    end

    def verify!(reader, digest)
      return if records.empty?
      parents = {}
      topics = {}
      records.each do |id, fields|
        topics[id] = nil
        target = fields.fetch("reply_to")
        next if target.zero?
        parents[id] = target
        topics[target] = nil
      end
      topic = nil
      reader.each do |row|
        id = row.fetch("id")
        case row.fetch("type")
        when "forum" then topic = nil
        when "topic" then topic = id
        when "post"
          next unless topics.key?(id)
          raise Invalid, "Missing or ambiguous topic for post controls" unless topic && !topics[id]
          topics[id] = topic
        end
      end
      raise Invalid, "Discussions changed while checking individual posts" unless reader.digest == digest
      raise Invalid, "Post controls refer to an unavailable post" if topics.value?(nil)
      parents.each do |id, target|
        raise Invalid, "Reply crosses two discussions" unless topics.fetch(id) == topics.fetch(target)
      end
      self.class.cycles(parents) { raise Invalid, "Circular reply references" }
      records.freeze
    end
  end
end
