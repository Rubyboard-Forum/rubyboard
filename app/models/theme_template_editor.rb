class ThemeTemplateEditor
  attr_reader :theme, :part

  def initialize(theme, part)
    unless ThemeTemplate::DEFAULTS.key?(part) && theme.templates_editable? && theme.valid_options?
      raise ActiveRecord::RecordNotFound
    end
    @theme, @part = theme, part
  end

  def parent
    theme.template_parent if theme.child_theme?
  end

  def base_source
    theme.template_base.fetch(part) { ThemeTemplate::DEFAULTS.fetch(part) }
  end

  def base_version
    (parent || theme).manifest.fetch("version")
  end

  def source
    override&.fetch("source") || base_source
  end

  def override
    theme.template_overrides[part]
  end

  def changed?
    override && (override["base"] != base_source || override["version"] != base_version)
  end

  def revision
    Digest::SHA256.hexdigest([theme.id, theme.revision, part, parent&.revision, base_source].to_json)
  end

  def history
    theme.template_versions.where(part: part).order(id: :desc)
  end

  def save!(source, revision:)
    write!(ThemeTemplate.new(part, source).source, revision: revision)
  end

  def restore!(version, revision:)
    raise ActiveRecord::RecordNotFound unless version.to_s.match?(/\A[1-9][0-9]{0,18}\z/)
    save!(history.find(version).source, revision: revision)
  end

  def revert!(revision:)
    write!(nil, revision: revision)
  end

  private

  def write!(replacement, revision:)
    theme.with_lock do
      # Reload both sides before comparing. Two owners may be working in a family.
      theme.template_parent&.lock! if theme.child_theme?
      raise BoardExtension::Invalid, I18n.t("templates.errors.stale") unless revision == self.revision

      next if !override && replacement == base_source
      changes = theme.template_overrides.except(part)
      if replacement
        theme.check_template_palette!
        changes[part] = { "source" => replacement, "base" => base_source, "version" => base_version }
      end
      next if changes == theme.template_overrides

      ThemeTemplateVersion.record!(theme, part, source)
      theme.update!(template_overrides: changes, updated_at: Time.current)
    end
  end
end
