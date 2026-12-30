module MemberMenuHelper
  def menu_picture(icon)
    tag.img src: "/categories/#{icon}.svg", class: "menu-icon", width: 16, height: 16, alt: "", aria: { hidden: true }
  end

  def member_shortcut(symbol, label, path, count = 0)
    link_to path, class: "member-shortcut", aria: { current: ("page" if request.path == path) } do
      glyph = case symbol
      when :starred then menu_picture(:star)
      when :computer then menu_picture(:computer)
      else tag.span(class: "menu-icon #{symbol}", aria: { hidden: true })
      end
      badge = tag.strong(" (#{count})", class: "menu-count") if count.positive?
      safe_join([glyph, tag.span(label), badge].compact)
    end
  end
end
