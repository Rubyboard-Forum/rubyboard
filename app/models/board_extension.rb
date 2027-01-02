class BoardExtension < ApplicationRecord
  include TemplateFamily
  class Invalid < StandardError; end

  MAX_SIZE = ExtensionPackage::MAX_SIZE
  SAMPLE_THEMES = %w[common-room night-shift press dial-up field-notes tactical vinyl].freeze
  SAMPLE_PLUGINS = {
    "conversation" => %w[live-chat recent-topics unanswered poll-booth],
    "club" => %w[club-diary meetup club-faq webring],
    "collection" => %w[photo-strip members-picks on-this-day],
    "personal" => %w[watch-desk draft-shelf search-book last-visit]
  }.transform_values(&:freeze).freeze
  SAMPLES = (SAMPLE_THEMES + SAMPLE_PLUGINS.values.flatten).index_with do |slug|
    %w[tactical vinyl].include?(slug) ? "zip" : "json"
  end.freeze
  COLORS = ThemePalette::COLORS
  HOOKS = BoardPlugin::LOCATIONS
  scope :enabled, -> { where(active: true) }
  scope :plugins, -> { where(kind: "plugin") }
  scope :themes, -> { where(kind: "theme") }
  has_many :chat_lines
  has_many :theme_images
  has_many :addon_links

  # The upgrade rehearsal can render a board that predates this column.
  def self.offered
    column_names.include?("member_choice") ? themes.where(member_choice: true) : none
  end

  def self.for_preference(key)
    id = /\Atheme-([1-9][0-9]{0,17})\z/.match(key.to_s)&.[](1)
    offered.find_by(id: id) if id
  end

  def self.skin_for(member, preview: nil)
    selected = preview
    if !selected && (!member || !%w[blue midnight].include?(member.theme))
      selected = for_preference(member&.theme)
      selected = themes.enabled.first unless selected&.valid_options?
    end
    selected if selected&.valid_options?
  end

  def self.sample_filename(slug)
    format = SAMPLES.fetch(slug) { raise ActiveRecord::RecordNotFound }
    "#{slug}.#{format}"
  end

  def self.sample(slug)
    Rails.root.join("packages", sample_filename(slug)).binread
  end

  # These are the bundled, read-only presets. Load just the small
  # manifest on each edit, without decoding or resampling the photographs.
  def self.sample_theme_options(slug)
    filename = sample_filename(slug)
    text = if filename.end_with?(".zip")
      Zip::File.open(Rails.root.join("packages", filename)) { |archive| archive.read(ExtensionPackage::MANIFEST) }
    else
      sample(slug)
    end
    data = JSON.parse(text)
    validate_manifest!(data)
    raise Invalid, I18n.t("design.unsupported") unless data["kind"] == "theme"
    data.fetch("options")
  end

  def self.start_theme!
    options = {
      "layout" => "classic", "font" => "Verdana", "banner" => "mountains", "mark" => "ruby",
      "accent" => "#183a64", "highlight" => "#305d8e", "surface" => "#ffffff", "stripe" => "#e6f0fb",
      "link" => "#163e70", "page" => "#cedff1", "lettering" => "#10213f", "design" => ThemeDesign::DEFAULTS
    }
    theme = { "api" => 2, "kind" => "theme", "version" => "1.0.0", "name" => I18n.t("design.name"),
      "slug" => "theme-#{SecureRandom.hex(5)}", "options" => options }
    install!(JSON.generate(theme))
  end

  def self.install!(bytes)
    package = ExtensionPackage.new(bytes)
    data = package.manifest
    transaction do
      extension = create!(slug: data.fetch("slug"), kind: data.fetch("kind"), manifest: data)
      ThemeImage.attach!(extension, package.images)
      extension
    end
  rescue ActiveRecord::RecordNotUnique
    raise Invalid, "That package is already installed. Open its settings to make changes."
  rescue BoardImage::Invalid => error
    raise Invalid, error.message
  end

  def self.install_addon!(key)
    addon = Rubyboard::Addons[key] or raise ActiveRecord::RecordNotFound
    data = addon.manifest
    validate_manifest!(data, addon: addon)
    create!(slug: key, server_key: key, kind: data.fetch("kind"), manifest: data)
  rescue ActiveRecord::RecordNotUnique
    raise Invalid, I18n.t("addons.conflict")
  end

  def self.active_addon(key)
    return unless column_names.include?("server_key")
    enabled.plugins.find_by(server_key: key)&.then { |plugin| plugin if plugin.valid_options? }
  end

  def self.validate_manifest!(data, addon: nil)
    unless data.is_a?(Hash) && data.keys.sort == %w[api kind name options slug version] &&
        data["api"].is_a?(Integer) && [1, 2].include?(data["api"]) &&
        %w[theme plugin].include?(data["kind"]) && data["options"].is_a?(Hash)
      raise Invalid, "Expected a RubyBoard theme or plugin manifest for API 1 or 2."
    end
    unless valid_label?(data["name"], 50) && data["slug"].is_a?(String) &&
        data["slug"].match?(/\A[a-z][a-z0-9-]{1,39}\z/) &&
        data["version"].is_a?(String) && data["version"].match?(/\A\d{1,4}\.\d{1,4}\.\d{1,4}\z/)
      raise Invalid, "Check the name, slug and version."
    end
    if addon
      unless data["slug"] == addon.key && data["kind"] == addon.manifest["kind"] &&
          (!addon.plugin? || data["options"]["component"] == addon.namespace)
        raise Invalid, I18n.t("addons.conflict")
      end
    end
    if data["kind"] == "theme"
      ThemePalette.new(data["options"], api: data["api"]).validate!
    else
      BoardPlugin.validate!(data["options"], api: data["api"], server_key: addon&.key)
    end
  end

  def self.valid_label?(value, size)
    value.is_a?(String) && value.valid_encoding? && value.present? && value.length <= size && !value.match?(/[[:cntrl:]<>]/)
  end

  def options = manifest.fetch("options")
  def name = manifest.fetch("name")
  def theme? = kind == "theme"
  def needs_entries? = !theme? && ClubPluginEntries::FIELDS.key?(component) && options["entries"].blank?
  def offered? = theme? && has_attribute?(:member_choice) && member_choice?
  def live? = active? || offered?
  def preference_key = "theme-#{id}"
  def component = options["component"]
  def chat? = !theme? && component == "chat"
  def plugin = BoardPlugin.find(component)
  def palette = ThemePalette.new(options, api: manifest.fetch("api"))
  def audience = options.fetch("audience", chat? ? "members" : "everyone")
  def revision = updated_at.utc.iso8601(6)

  def server? = has_attribute?(:server_key) && !server_key.nil?
  def server_addon = server? ? Rubyboard::Addons[server_key] : nil

  def valid_options?
    return false unless manifest.is_a?(Hash) && manifest["kind"] == kind && manifest["slug"] == slug
    return false if server? && !server_addon
    self.class.validate_manifest!(manifest, addon: server_addon)
    true
  rescue Invalid
    false
  end

  def visible_to?(member)
    valid_options? && (audience == "everyone" || (member ? audience == "members" : audience == "guests"))
  end

  def editable_options
    return options if manifest["api"] == 2

    if theme?
      options.merge("mark" => "ruby", "lettering" => options["banner"] == "orbit" ? "#fff9b4" : "#101e37")
    else
      options.merge("audience" => audience)
    end
  end

  # Keep the component and package identity fixed. Changing a chat room
  # into a guest notice must never be able to expose a private transcript.
  def configure!(settings:, artwork:, remove:, revision:)
    changes = editable_options.merge(settings.except("name"))
    raise Invalid, "You cannot change the plugin component." unless changes["component"] == component
    data = manifest.merge("api" => 2, "options" => changes, "name" => settings.fetch("name", name))
    raise Invalid, I18n.t("extensions.missing_component") if server? && !server_addon
    self.class.validate_manifest!(data, addon: server_addon)
    slots = remove | artwork.keys
    unless slots.empty? || (theme? && (slots - ThemeImage::SLOTS).empty?)
      raise Invalid, "Unknown artwork slot."
    end
    raise Invalid, "Choose either replace or remove for each image." if (remove & artwork.keys).any?

    converted = artwork.to_h { |slot, bytes| [slot, ThemeImage.convert(slot, bytes)] }
    with_lock do
      raise Invalid, "Someone changed this package. Reload and review its settings." unless revision == self.revision
      if active? && ClubPluginEntries::FIELDS.key?(component) && changes["entries"].blank?
        raise Invalid, I18n.t("library.empty_active")
      end
      if slots.any?
        theme_images.where(slot: slots).delete_all
        ExtensionPackage.check_size!(theme_images.sum("length(data)") + converted.values.sum(&:bytesize))
        ThemeImage.attach!(self, converted)
      end
      update!(manifest: data, updated_at: Time.current)
    end
  rescue BoardImage::Invalid => error
    raise Invalid, error.message
  end

  # A copy is an independent, inactive package. Copy normalized images
  # directly so saving several variations never recompresses a JPEG.
  def copy!(as_child: false, label: nil)
    raise Invalid, I18n.t("addons.managed") if server?
    with_lock do
      raise Invalid, I18n.t("extensions.missing_component") unless valid_options?
      if as_child && (!templates_editable? || child_theme?)
        raise Invalid, I18n.t("templates.errors.parent")
      end
      label ||= I18n.t(as_child ? "templates.child_name" : "extensions.copy_name", name: name).truncate(50, omission: "…")
      base = as_child ? manifest.merge("api" => 2, "options" => editable_options.except("templates")) : portable_manifest
      data = base.merge("slug" => available_slug, "name" => label)
      self.class.validate_manifest!(data)
      copy = self.class.new(slug: data.fetch("slug"), kind: kind, manifest: data)
      copy.template_parent = self if as_child
      copy.save!
      ThemeImage.attach!(copy, theme_images.pluck(:slot, :data).to_h)
      copy
    end
  rescue BoardImage::Invalid => error
    raise Invalid, error.message
  end

  # Offering a theme and choosing the board default are independent.
  # Withdraw in the same transaction so an old preference cannot silently
  # come back when a package is offered again.
  def offer!(on, revision:)
    with_lock do
      raise Invalid, I18n.t("member_themes.changed") unless revision == self.revision
      raise Invalid, I18n.t("member_themes.invalid") unless theme? && (!on || valid_options?)

      update!(member_choice: on)
      Member.where(theme: preference_key).update_all(theme: "classic") unless on
    end
  end

  def switch!(on)
    with_lock do
      raise Invalid, "Check the package before activating it." if on && !valid_options?
      raise Invalid, I18n.t("library.empty") if on && needs_entries?
      self.class.enabled.themes.where.not(id: id).update_all(active: false, updated_at: Time.current) if theme? && on
      update!(active: on)
    end
  end

  def remove!
    with_lock do
      raise Invalid, I18n.t("member_themes.active") if offered?
      raise Invalid, "Deactivate the package first." if active?
      raise Invalid, I18n.t("templates.errors.in_use") if templates_editable? && template_children.exists?
      destroy!
    end
  end

  private

  def available_slug
    taken = self.class.pluck(:slug).to_set
    base = slug.sub(/-copy(?:-\d+)?\z/, "")
    1.upto(taken.size + 1) do |index|
      suffix = index == 1 ? "-copy" : "-copy-#{index}"
      candidate = base.first(40 - suffix.length) + suffix
      return candidate unless taken.include?(candidate)
    end
  end
end
