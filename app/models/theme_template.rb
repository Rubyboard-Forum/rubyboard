# Templates reorder named fragments. The views own all markup, URLs and permission checks.
class ThemeTemplate
  DEFAULT_SLOTS = {
    "index" => %w[announcement before edition forums sidebar sections after statistics online],
    "author" => %w[name badges avatar stats profile plugins],
    "message" => %w[reply subject body photos files plugins signature actions]
  }.transform_values(&:freeze).freeze
  DEFAULTS = DEFAULT_SLOTS.transform_values do |slots|
    slots.map { |slot| "[#{slot}]" }.join("\n").freeze
  end.freeze
  OPTIONAL = {
    "index" => %w[edition sections statistics online recent heading line],
    "author" => %w[badges avatar stats profile line],
    "message" => %w[signature line]
  }.transform_values(&:freeze).freeze
  REQUIRED = {
    "index" => %w[announcement before forums sidebar after],
    "author" => %w[name plugins],
    "message" => %w[reply subject body photos files plugins actions]
  }.transform_values(&:freeze).freeze
  LIMIT = 768
  Slot = Data.define(:name, :text)

  attr_reader :slots

  def self.validate!(sources)
    unless sources.is_a?(Hash) && (sources.keys - DEFAULTS.keys).empty?
      raise BoardExtension::Invalid, I18n.t("templates.errors.unknown")
    end
    sources.each { |part, source| new(part, source) }
  end

  def initialize(part, source)
    unless DEFAULTS.key?(part) && source.is_a?(String) && source.valid_encoding? && source.bytesize <= LIMIT
      invalid!(:size, size: LIMIT)
    end
    required = REQUIRED.fetch(part)
    allowed = required + OPTIONAL.fetch(part)
    @slots = []
    names = []
    source.lines.each_with_index do |line, index|
      invalid!(:line, line: index + 1) if line.delete("\r\n\t").match?(/[[:cntrl:]]/)
      next if line.strip.empty?

      token = /\A\[([a-z]+)\](?: (.+))?\z/.match(line.strip)
      name, text = token&.captures
      invalid!(:line, line: index + 1) unless allowed.include?(name)
      if name == "heading"
        invalid!(:heading, line: index + 1) unless BoardExtension.valid_label?(text, 70) && !text.match?(/[\[\]]/)
      elsif text
        invalid!(:line, line: index + 1)
      end
      invalid!(:duplicate, slot: name) if names.include?(name)
      names << name
      slots << Slot.new(name, text)
    end
    missing = required - names
    invalid!(:missing, slot: missing.first) if missing.any?
    if part == "index" && names.index("forums") > names.index("sidebar")
      invalid!(:sidebar)
    end
  end

  def source
    slots.map { |slot| ["[#{slot.name}]", slot.text].compact.join(" ") }.join("\n")
  end

  private

  def invalid!(key, **options)
    raise BoardExtension::Invalid, I18n.t("templates.errors.#{key}", **options)
  end
end
