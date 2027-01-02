# Each switch selects an existing view or style. Package authors can mix
# these freely, but a manifest can never name a partial, file path or URL.
class ThemeDesign
  CHOICES = {
    "index" => %w[table letters tiles gallery gazette terminal directory activity edition],
    "topics" => %w[table stream compact extracts],
    "authors" => %w[left right top],
    "entry" => %w[auto classic ledger byline],
    "sidebar" => %w[inline left right],
    "width" => %w[standard narrow wide],
    "density" => %w[normal tight spacious],
    "navigation" => %w[standard tabs top flat club toolbar masthead],
    "masthead" => %w[original strip tall],
    "wordmark" => %w[original print italic mono pixel sans],
    "backing" => %w[none panel],
    "headings" => %w[original line stamp squared],
    "icons" => %w[folders disks supply vinyl nature news radio seaside arcade camera postal blossom letters lamps],
    "categories" => %w[original matching plain],
    "paper" => %w[plain dots grid cloth diagonal]
  }.transform_values(&:freeze).freeze
  DEFAULTS = CHOICES.transform_values(&:first).freeze
  ENTRY_BY_ICONS = { "supply" => "ledger", "vinyl" => "byline" }.freeze
  GROUPS = [%w[index topics authors entry sidebar width density], %w[navigation masthead wordmark backing headings icons categories paper]].freeze
  SCENES = {
    "coast" => "#f8eabd", "sunset" => "#251742", "radio" => "#0b201d",
    "airmail" => "#f7ebcf", "film" => "#232326", "fuji" => "#f2e7cb"
  }.freeze

  def self.validate!(selection)
    valid = selection.is_a?(Hash) && selection.all? { |key, value| CHOICES[key]&.include?(value) }
    raise BoardExtension::Invalid, I18n.t("design.unsupported") unless valid
  end

  def self.resolve(theme)
    DEFAULTS.merge(theme.options.fetch("design", {}))
  end
end
