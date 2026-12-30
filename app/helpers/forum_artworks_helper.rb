module ForumArtworksHelper
  def custom_smileys
    @custom_smileys ||= ForumArtwork.smileys.to_a
  end

  def smiley_shortcuts
    @smiley_shortcuts ||= custom_smileys.each_with_object({}) do |art, result|
      art.shortcuts.each { |token| result[token] = art }
    end
  end

  def editor_smilies
    PostMarkup::SMILIES.sort_by { |_, name| -Smilies::PACK_ORDER.fetch(Smilies.pack(name)) }
  end

  def editor_aliases
    custom_smileys.select(&:visible?).each_with_object(Smilies::SHORTCUTS.dup) do |art, aliases|
      shortcuts = art.shortcuts
      shortcuts.drop(1).each { |token| aliases[token] = shortcuts.first }
    end
  end

  def discussion_icons(kind, records)
    key = kind == :topic ? :topic_id : :post_id
    by_id = records.index_by(&:id)
    rows = ForumArtworkLink.joins(:forum_artwork).merge(ForumArtwork.published)
      .where(key => by_id.keys).pluck(key, :forum_artwork_id, "forum_artworks.forum_id", "forum_artworks.label")
    rows.each_with_object({}) do |(id, art, forum, label), icons|
      next if forum && (kind == :topic ? by_id.fetch(id).forum_id : @forum.id) != forum
      icons[id] = tag.img(src: forum_artwork_path(art), alt: label, title: label, class: "discussion-icon", loading: "lazy")
    end
  end
end
