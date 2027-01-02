module ExtensionReplacementsHelper
  def replacement_rows(installed, change)
    incoming = change.incoming
    rows = [[t("replacement.version"), installed.manifest["version"], incoming.manifest["version"]]]
    rows << [t("extensions.name"), installed.name, incoming.name] if installed.name != incoming.name
    if installed.manifest["api"] != incoming.manifest["api"]
      rows << ["API", installed.manifest["api"], incoming.manifest["api"]]
    end
    before, after = installed.editable_options, incoming.editable_options
    (before.keys | after.keys).each do |field|
      next if before[field] == after[field]
      case field
      when "design"
        old_design, new_design = ThemeDesign.resolve(installed), ThemeDesign.resolve(incoming)
        ThemeDesign::CHOICES.each_key do |part|
          next if old_design[part] == new_design[part]
          rows << [t("design.labels.#{part}"), t("design.choices.#{part}.#{old_design[part]}"),
            t("design.choices.#{part}.#{new_design[part]}")]
        end
      when "templates"
        ThemeTemplate::DEFAULTS.each do |part, default|
          old, replacement = before.fetch(field, {}).fetch(part, default), after.fetch(field, {}).fetch(part, default)
          next if old == replacement
          rows << [t("templates.parts.#{part}"), safe_join(old.lines(chomp: true), tag.br),
            safe_join(replacement.lines(chomp: true), tag.br)]
        end
      when "entries"
        rows << [t("design.entries"), entry_list(before[field]), entry_list(after[field])]
      else
        rows << [option_label(field), option_value(field, before[field]), option_value(field, after[field])]
      end
    end
    if installed.theme?
      images = installed.theme_images.pluck(:slot, :digest).to_h
      ThemeImage::SLOTS.each do |slot|
        bytes = change.images[slot]
        next if images[slot] == (bytes && Digest::SHA256.hexdigest(bytes))
        old = images[slot] ? t("replacement.custom") : t("replacement.default")
        new_value = bytes ? t("replacement.new_image") : t("replacement.default")
        rows << [t("extensions.artwork.#{slot}"), old, new_value]
      end
    end
    rows
  end

  private

  def entry_list(entries)
    return t("replacement.empty") if entries.blank?
    safe_join(entries.map { |entry| tag.p(entry.values.compact_blank.join(" · ")) })
  end

  def option_label(field)
    case field
    when *ThemePalette::COLORS, "lettering" then t("extensions.palette.#{field}")
    when "hook" then t("extensions.location")
    when "lines" then t("replacement.lines")
    else t("extensions.#{field}")
    end
  end

  def option_value(field, value)
    return t("replacement.empty") if value.blank?
    case field
    when "hook" then t("extensions.locations.#{value}")
    when "audience", "banner", "mark", "layout" then t("extensions.#{field}s.#{value}")
    else value
    end
  end
end
