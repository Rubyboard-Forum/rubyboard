module ApplicationHelper
  def author_link(member)
    if member.suspended_at? && !member.password_digest?
      @archived_authors ||= {}
      reference = @archived_authors[member.id] ||= ImportReference.find_by(kind: "author", local_id: member.id)
      return tag.span("#{reference.original_name} (archived)") if reference
    end
    link_to member.name, member
  end

  def pixel(name, label = nil)
    tag.span(class: "pixel #{name}", role: label ? "img" : nil, aria: { label: label, hidden: label ? nil : true })
  end

  def post_tool(action, label, url)
    link_to "", url, class: "post-tool #{action}", title: label, aria: { label: label }
  end

  def post_link(post, show_post: nil)
    index = Post.where(topic_id: post.topic_id).where("id < ?", post.id).count
    topic_path(post.topic_id, page: index / board_config.posts_per_page + 1,
      show_post: show_post, anchor: "post-#{post.id}")
  end

  def restriction_durations
    Sanction::DURATIONS.keys.map { |key| [t("moderation_forms.duration.#{key}"), key] }
  end

  def stamp(record)
    local = record.created_at.in_time_zone
    time_tag local, l(local, format: :board), title: Time.zone.name
  end

  def folder(unread)
    status = unread ? t("ui.unread_posts") : t("ui.read") if current_member
    pixel(unread ? "unread" : "read", status)
  end

  TOOL_ICONS = %i[forums posts members home search filters check key register quote photo youtube].freeze
  LINE_ICONS = {
    undo: "M9 5 3 11l6 6M3 11h11a6 6 0 0 1 6 6v2",
    redo: "m15 5 6 6-6 6m6-6H10a6 6 0 0 0-6 6v2",
    numbers: "M9 6h12M9 12h12M9 18h12M3 4h1v5M2 14q4-3 4 0l-4 5h4",
    settings: "M2 5h4V3h4v2h12v2H10v2H6V7H2z M2 11h12V9h4v2h4v2h-4v2h-4v-2H2z M2 17h6v-2h4v2h10v2H12v2H8v-2H2z",
    link: "M9 15l6-6m-5-2 2-2a5 5 0 1 1 7 7l-2 2m-3 3-2 2a5 5 0 0 1-7-7l2-2",
    code: "m7 7-5 5 5 5m10-10 5 5-5 5M14 4l-4 16",
    list: "M3 6h1m4 0h13M3 12h1m4 0h13M3 18h1m4 0h13",
    spoiler: "M3 3l18 18M9 5.5C14 4 19 7 22 12l-3 4M6 7C4 8 3 10 2 12c4 6 9 8 15 5M10 10a3 3 0 0 0 4 4",
    down: "M4 8h16l-8 9z", star: "m12 1 3.3 7 7.7 1-5.6 5.5 1.4 7.5-6.8-3.6L5 22l1.5-7.5L1 9l7.7-1z"
  }.freeze

  def icon(name)
    if TOOL_ICONS.include?(name)
      @board_tools ||= image_path("board-tools.svg")
      tag.svg(viewBox: "0 0 16 16", class: "icon tool-art #{name}", aria: { hidden: true }) do
        tag.use(href: "#{@board_tools}##{name}")
      end
    else
      tag.svg(viewBox: "0 0 24 24", class: "icon #{name}", aria: { hidden: true }) do
        tag.path(d: LINE_ICONS.fetch(name))
      end
    end
  end
end
