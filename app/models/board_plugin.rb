# Registers components supplied by trusted server code. Uploaded packages
# choose from this registry. They cannot select a class or a template path.
class BoardPlugin
  LOCATIONS = %w[before_forums after_forums forum_header after_topic].freeze
  AUDIENCES = %w[everyone members guests].freeze
  HOME = LOCATIONS.first(2).freeze
  Component = Data.define(:name, :partial, :locations, :audiences, :line_range, :server_key) do
    def panel? = partial.present?
  end

  def self.register(name, partial:, locations: LOCATIONS, audiences: AUDIENCES, lines: nil, server_key: nil)
    panel = partial&.match?(%r{\A[a-z0-9_]+(?:/[a-z0-9_]+)+\z}) && locations.any?
    no_panel = server_key && partial.nil? && locations.empty? && lines.nil?
    unless name.match?(/\A[a-z][a-z0-9_]{1,39}\z/) && (panel || no_panel) &&
        (locations - LOCATIONS).empty? && audiences.any? && (audiences - AUDIENCES).empty? &&
        (!lines || lines.is_a?(Range) && lines.min >= 1 && lines.max <= 50)
      raise ArgumentError, "Invalid board plugin registration"
    end
    definition = Component.new(name, partial.freeze, locations.dup.freeze, audiences.dup.freeze, lines, server_key)
    raise ArgumentError, "Plugin name already registered" if components.key?(name) && components[name] != definition
    components[name] = definition
  end

  def self.components = @components ||= {}
  def self.find(name) = components[name]

  register "chat", partial: "boards/chat", locations: HOME, audiences: %w[members], lines: 5..50
  register "notice", partial: "boards/notice"
  register "recent", partial: "boards/topic_activity", lines: 1..12
  register "unanswered", partial: "boards/topic_activity", lines: 1..12

  register "club_diary", partial: "boards/club_diary", locations: HOME
  register "webring", partial: "boards/webring"
  register "club_faq", partial: "boards/club_faq"

  %w[watch_desk draft_shelf search_book last_visit].each do |name|
    register name, partial: "boards/personal_desk", locations: HOME, audiences: %w[members], lines: 1..12
  end

  register "poll_booth", partial: "community_plugins/poll_booth", lines: 1..8
  register "members_picks", partial: "community_plugins/members_picks", lines: 1..12
  register "photo_strip", partial: "community_plugins/photo_strip", lines: 1..12
  register "on_this_day", partial: "community_plugins/on_this_day", lines: 1..12

  def self.validate!(options, api:, server_key: nil)
    type = options["component"]
    definition = find(type)
    unless definition && definition.server_key == server_key && (api == 2 || %w[chat notice].include?(type))
      raise BoardExtension::Invalid, "This board does not have the requested plugin component."
    end

    unless definition.panel?
      return if api == 2 && options.keys.sort == %w[audience component] && definition.audiences.include?(options["audience"])
      raise BoardExtension::Invalid, "Check the add-on audience."
    end

    keys = %w[component heading hook text]
    keys << "audience" if api == 2
    keys << "lines" if definition.line_range
    lists_entries = ClubPluginEntries::FIELDS.key?(type)
    keys << "entries" if lists_entries
    audience = options.fetch("audience", definition.audiences.first)
    unless options.keys.sort == keys.sort && definition.locations.include?(options["hook"]) &&
        (api == 2 || HOME.include?(options["hook"])) && definition.audiences.include?(audience)
      raise BoardExtension::Invalid, "Check the plugin fields, audience and position."
    end
    unless BoardExtension.valid_label?(options["heading"], 60) &&
        (BoardExtension.valid_label?(options["text"], 300) || (type != "notice" && options["text"] == ""))
      raise BoardExtension::Invalid, "Use a heading up to 60 characters and plain text up to 300 characters."
    end
    if (range = definition.line_range) && !(options["lines"].is_a?(Integer) && range.cover?(options["lines"]))
      raise BoardExtension::Invalid, "Choose between #{range.min} and #{range.max} rows."
    end
    ClubPluginEntries.validate!(type, options["entries"]) if lists_entries
  end

  # Use the same read permissions and removal scope as the topic list.
  # A forum or topic hook never advertises another forum's activity.
  def self.topic_activity(plugin, reader, forum: nil, topic: nil)
    scope = Topic.visible_to(reader)
    scope = scope.where(forum_id: forum.id) if forum
    scope = scope.where.not(id: topic.id) if topic
    scope = ForumMute.excluding_muted(scope, reader) if reader && !forum
    posts = Post.select(:topic_id)
    if plugin.component == "unanswered"
      posts = posts.group(:topic_id).having("COUNT(*) = 1")
      scope = scope.where(locked: false)
    end
    scope.where(id: posts).recent.limit(plugin.options.fetch("lines")).includes(:forum)
  end
end
