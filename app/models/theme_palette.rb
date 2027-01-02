# The CSS endpoint interpolates only values from these closed sets.
class ThemePalette
  COLORS = %w[accent highlight surface stripe link page].freeze
  FONTS = %w[Verdana Georgia Arial Tahoma Trebuchet Courier].freeze
  LAYOUTS = %w[classic bevel compact journal press club desk].freeze
  # Plain and paper follow the selected colours. Artwork uses a reference
  # colour behind the name so a preset also works without uploaded images.
  BANNER_BACKGROUNDS = {
    "mountains" => "#f7c4c6", "orbit" => "#1b1264", "plain" => "accent",
    "field_book" => "#345b47", "paper" => "surface"
  }.merge(ThemeDesign::SCENES).freeze
  BANNERS = BANNER_BACKGROUNDS.keys.freeze
  CONTRAST = {
    minimum: 4.5, threshold: 0.18, light: "#eef3fa", dark: "#121923", banners: BANNER_BACKGROUNDS
  }.freeze
  MARKS = %w[ruby none].freeze
  BASE = (COLORS + %w[layout banner font]).freeze
  EXTRA = %w[mark lettering].freeze
  COLOR = /\A#[0-9A-Fa-f]{6}\z/

  def initialize(options, api:)
    @options, @api = options, api
  end

  def validate!
    keys = @api == 1 ? BASE : BASE + EXTRA
    if @api == 2 && @options.key?("design")
      ThemeDesign.validate!(@options["design"])
      keys += %w[design]
    end
    if @api == 2 && @options.key?("templates")
      ThemeTemplate.validate!(@options["templates"])
      keys += %w[templates]
    end
    unless @options.keys.sort == keys.sort && LAYOUTS.include?(@options["layout"]) &&
        BANNERS.include?(@options["banner"]) && FONTS.include?(@options["font"]) &&
        COLORS.all? { |key| color?(@options[key]) }
      raise BoardExtension::Invalid, "Check the layout, banner, font and six colours in the theme."
    end

    if @api == 1
      unless %w[bevel classic].include?(@options["layout"]) && %w[orbit mountains].include?(@options["banner"]) &&
          %w[Verdana Georgia Arial Tahoma].include?(@options["font"])
        raise BoardExtension::Invalid, "Use theme API 2 for the additional fonts, layouts and banners."
      end
      return
    end
    unless MARKS.include?(@options["mark"]) && color?(@options["lettering"])
      raise BoardExtension::Invalid, "Choose a board mark and a six-digit colour for the banner lettering."
    end
    check_contrast!
  end

  def dark? = luminance(@options.fetch("surface")) < CONTRAST[:threshold]

  # Small dates and notes sit on alternating rows and occasionally on
  # the body itself. Darken or lighten the ink until all three are readable.
  def secondary_ink
    surfaces = @options.values_at("surface", "stripe")
    surfaces << "#c0c0c0" if !dark? && @options["layout"] == "bevel"
    choices = dark? ? %w[#becada #d5dfed #eef3fa] : %w[#47556b #35445c #24334e #121923]
    choices.find { |color| surfaces.all? { |background| readable?(color, background) } } || choices.last
  end

  # An optional nameplate uses the same solid colour as the contrast check.
  # A photograph can vary behind the title as the screen gets narrower.
  def title_background
    shade = BANNER_BACKGROUNDS.fetch(@options.fetch("banner"))
    @options.fetch(shade, shade)
  end

  def font
    case @options.fetch("font")
    when "Trebuchet" then '"Trebuchet MS",Arial'
    when "Courier" then '"Courier New",monospace'
    else @options.fetch("font")
    end
  end

  private

  def color?(value) = value.is_a?(String) && COLOR.match?(value)

  def luminance(color)
    r, g, b = color.delete_prefix("#").scan(/../).map do |hex|
      channel = hex.hex / 255.0
      channel <= 0.04045 ? channel / 12.92 : ((channel + 0.055) / 1.055)**2.4
    end
    0.2126 * r + 0.7152 * g + 0.0722 * b
  end

  def readable?(ink, background)
    low, high = [luminance(ink), luminance(background)].minmax
    (high + 0.05) / (low + 0.05) >= CONTRAST[:minimum]
  end

  def check_contrast!
    %w[accent highlight].each do |slot|
      check_pair!(slot, "#ffffff", @options.fetch(slot))
    end
    ink = dark? ? CONTRAST[:light] : CONTRAST[:dark]
    %w[surface stripe].each do |slot|
      check_pair!(slot, ink, @options.fetch(slot))
      check_pair!("link_#{slot}", @options.fetch("link"), @options.fetch(slot))
    end
    check_pair!("lettering", @options.fetch("lettering"), title_background)
  end

  def check_pair!(key, ink, background)
    return if readable?(ink, background)

    raise BoardExtension::Invalid, I18n.t("extensions.contrast_help.#{key}")
  end
end
