module TemplateFamily
  extend ActiveSupport::Concern

  included do
    belongs_to :template_parent, class_name: "BoardExtension", optional: true
    has_many :template_children, class_name: "BoardExtension", foreign_key: :template_parent_id
    has_many :template_versions, class_name: "ThemeTemplateVersion"
  end

  def templates_editable?
    theme? && !server? && has_attribute?(:template_overrides)
  end

  def child_theme?
    templates_editable? && template_parent_id.present?
  end

  def template_base
    if child_theme?
      parent = template_parent
      unless parent&.templates_editable? && !parent.child_theme? && parent.valid_options?
        raise BoardExtension::Invalid, I18n.t("templates.errors.parent")
      end
      parent.template_sources
    else
      options.fetch("templates", {})
    end
  end

  def template_sources
    return options.fetch("templates", {}) if theme? && server?
    return {} unless templates_editable?
    template_base.merge(template_overrides.transform_values { |entry| entry.fetch("source") })
  end

  # A template-bearing download uses API 2, which also checks colour contrast.
  # Catch incompatible old palettes before saving an edit that couldn't be shared.
  def check_template_palette!
    ThemePalette.new(editable_options, api: 2).validate! if manifest["api"] == 1
  end

  def detach_templates!(revision:)
    with_lock do
      raise ActiveRecord::RecordNotFound unless child_theme?
      template_parent.lock!
      editor = ThemeTemplateEditor.new(self, "index")
      raise BoardExtension::Invalid, I18n.t("templates.errors.stale") unless revision == editor.revision

      # Keep the parent's current templates as the standalone package's defaults.
      base = template_base
      data = manifest
      data = manifest.merge("api" => 2, "options" => editable_options.merge("templates" => base)) if base.any?
      self.class.validate_manifest!(data)
      edits = template_overrides.to_h do |part, entry|
        original = base.fetch(part) { ThemeTemplate::DEFAULTS.fetch(part) }
        [part, entry.merge("base" => original, "version" => data.fetch("version"))]
      end
      update!(template_parent: nil, manifest: data, template_overrides: edits, updated_at: Time.current)
    end
  end

  # Files and ordinary copies travel independently, without a board ID or edit history.
  def portable_manifest
    return manifest unless templates_editable?
    sources = template_sources
    return manifest if sources.empty?
    manifest.merge("api" => 2, "options" => editable_options.merge("templates" => sources))
  end
end
