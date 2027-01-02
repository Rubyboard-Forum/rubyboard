module BoardExtensionsHelper
  def theme_choices
    built_in = ReadingPreferences::THEMES.map { |key| [t("reading.themes.#{key}"), key] }
    offered = BoardExtension.offered.order(:id).filter_map do |package|
      [package.name, package.preference_key] if package.valid_options?
    end
    built_in + offered
  end

  def board_design
    @board_design ||= board_skin ? ThemeDesign.resolve(board_skin) : ThemeDesign::DEFAULTS
  end

  def design_attributes
    return {} unless board_skin
    attributes = board_design.transform_keys { |key| "data-#{key}" }
    # Keep installed LAN Party and The Crate packages working without re-upload.
    if attributes["data-entry"] == "auto"
      attributes["data-entry"] = ThemeDesign::ENTRY_BY_ICONS.fetch(board_design["icons"], "classic")
    end
    attributes
  end

  def category_symbol(category)
    return if category.symbol == "none" || board_design["categories"] == "plain"
    tag.span(class: "category-glyph", aria: { hidden: true }) do
      tag.img(src: "/categories/#{category.symbol}.svg", class: "category-symbol", alt: "", width: 20, height: 20)
    end
  end

  def directory_stamp(post)
    local = post.created_at.in_time_zone
    day = case local.to_date
    when Date.current then t("club.today")
    when Date.yesterday then t("club.yesterday")
    else l(local, format: t("club.date"))
    end
    time_tag local, "#{day}, #{l(local, format: t('club.hour'))}", title: l(local, format: :board)
  end

  def latest_discussions
    scope = TopicFeed.new(current_member, "recent").topics
    TopicList.new(scope, current_member, 1, per_page: 10)
  end

  # A list must never undo a member's choice to collapse a reply. Avoid
  # rendering long posts just to obtain a few words for the index.
  def reply_excerpt(post, length: 128)
    return if !post || post.body.blank? || post.body.bytesize > 8.kilobytes
    if current_member
      @excerpt_ignored ||= MemberIgnore.where(member: current_member).pluck(:ignored_id).to_set
      return if @excerpt_ignored.include?(post.member_id)
    end
    raw = PostMarkup.excerpt(post.body, post.markup, **post.rendering_options)
    raw.gsub(PostMarkup::PHOTO_TOKEN, "").squish.truncate(length, separator: /\s/, omission: "…")
  end

  def topic_kind(topic, polls)
    return "locked" if topic.locked?
    return "pinned" if topic.pinned?
    "poll" if polls.include?(topic.id)
  end

  def board_color_mode
    if board_skin
      return board_skin.palette.dark? ? "midnight" : "classic"
    end
    current_member&.theme == "midnight" ? "midnight" : "classic"
  end

  # Import palette and layout choices only. Never copy over an owner's
  # artwork just because they want to try a different combination.
  def design_starters
    @design_starters ||= BoardExtension::SAMPLE_THEMES.index_with do |slug|
      BoardExtension.sample_theme_options(slug)
    end
  end

  def package_location(plugin)
    t("extensions.locations.#{plugin.options.fetch('hook')}")
  end

  def package_audience(plugin)
    t("extensions.audiences.#{plugin.audience}")
  end
end
