# All parsers construct nodes from escaped text. A second, shared allowlist
# filters their output before it reaches any view or live preview.
class PostMarkup
  include ActionView::Helpers::TagHelper
  include ActionView::Helpers::OutputSafetyHelper
  include ActionView::Helpers::SanitizeHelper

  FORMATS = { "markdown" => "Markdown", "bbcode" => "BBCode", "plain" => "Plain text" }.freeze
  SMILIES = Smilies::NAMES
  TAGS = %w[strong em s u h3 h4 h5 ul ol li blockquote cite a pre code details summary span br].freeze
  ATTRIBUTES = %w[href rel class role aria-label title].freeze
  CUSTOM = %r{https?://[^\s<>"'\[\]]+|(?<![[:alnum:]]):[A-Za-z0-9][A-Za-z0-9_-]{0,38}:(?![[:alnum:]])}i
  SPECIAL = %r{https?://[^\s<>"'\[\]]+|#{Smilies::PATTERN}}i
  # Treat a disabled HTTP address as an opaque token, including punctuation
  # and fragments which might otherwise be mistaken for smiley shortcuts.
  LITERAL_URL = %r{https?://\S+}i
  LITERAL_SPECIAL = %r{#{LITERAL_URL}|#{Smilies::PATTERN}}i
  LITERAL_CUSTOM = %r{#{LITERAL_URL}|(?<![[:alnum:]]):[A-Za-z0-9][A-Za-z0-9_-]{0,38}:(?![[:alnum:]])}i
  PHOTO_TOKEN = /\{\{photo:([1-9]\d{0,18})\}\}/

  def self.render(source, markup, inline_photo: nil, quote_link: nil, smileys: {}, smileys_enabled: true, auto_links_enabled: true)
    parser = case markup
    when "markdown" then Markdown.new
    when "bbcode" then Bbcode.new
    else new
    end
    parser.smileys_enabled = smileys_enabled
    parser.auto_links_enabled = auto_links_enabled
    parser.smileys = smileys_enabled ? smileys : {}
    parser.inline_photo = inline_photo
    parser.quote_link = quote_link
    tags = inline_photo ? TAGS + %w[img] : TAGS
    attributes = inline_photo ? ATTRIBUTES + %w[src alt loading decoding download] : ATTRIBUTES
    parser.sanitize(parser.render(source.to_s), tags: tags, attributes: attributes)
  end

  # Use a readable excerpt in search, member activity and cross-format quotes.
  # Collapsed spoilers stay out of those excerpts.
  def self.excerpt(source, markup, **options)
    fragment = Nokogiri::HTML5.fragment(render(source, markup, **options).to_s)
    fragment.css("details").each { |node| node.content = "[Spoiler]" }
    fragment.css(".smiley").each { |node| node.content = node["title"] }
    fragment.css("pre, blockquote, li, h3, h4, h5, cite, details, br").each { |node| node.after("\n") }
    fragment.text.strip
  end

  def self.quote_offsets(source, markup)
    markup == "bbcode" ? Bbcode.new.quote_offsets(source.to_s) : []
  end

  def self.photo_placements(source, markup)
    placements = []
    collect = ->(id, offset) do
      placements << [offset, id]
      nil
    end
    render(source, markup, inline_photo: collect)
    placements
  end

  def render(source)
    offset = 0
    safe_join(source.lines.map do |line|
      result = render_photo(line, offset) || (line.start_with?("> ") ? tag.blockquote(plain_text(line.delete_prefix("> "))) : plain_text(line))
      offset += line.bytesize
      result
    end)
  end

  attr_writer :inline_photo, :quote_link, :smileys, :smileys_enabled, :auto_links_enabled

  protected

  def render_photo(line, offset)
    match = /\A#{PHOTO_TOKEN}\n?\z/.match(line)
    @inline_photo.call(match[1].to_i, offset) if match && @inline_photo
  end

  def literal(value)
    ERB::Util.html_escape(String.new(value.to_s))
  end

  def plain_text(raw)
    return literal(raw) if @smileys.blank?
    text(raw, plain: true)
  end

  def auto_links_enabled? = @auto_links_enabled != false

  def smileys_enabled? = @smileys_enabled != false

  def specials
    expression = auto_links_enabled? ? SPECIAL : LITERAL_SPECIAL
    return expression if @smileys.blank?
    @specials ||= Regexp.union(/(?<![[:alnum:]]):[A-Za-z0-9][A-Za-z0-9_-]{0,38}:(?![[:alnum:]])/, expression)
  end

  def text(raw, plain: false)
    pieces = []
    offset = 0
    pattern = plain ? (auto_links_enabled? ? CUSTOM : LITERAL_CUSTOM) : specials
    raw.to_enum(:scan, pattern).each do
      match = Regexp.last_match
      pieces << literal(raw[offset...match.begin(0)])
      token = match[0]
      if (plain && !@smileys.key?(token)) || (!auto_links_enabled? && token.match?(%r{\Ahttps?://}i))
        pieces << literal(token)
      elsif token.match?(%r{\Ahttps?://}i)
        address = token.sub(/[.,;:!?]+\z/, "")
        address = address.delete_suffix(")") if address.count(")") > address.count("(")
        pieces << link(address, address) << literal(token.delete_prefix(address))
      elsif (art = @smileys&.[](token))
        pieces << tag.span("", class: "smiley board-face-#{art.id}", title: token,
          role: "img", aria: { label: art.label.presence || token })
      else
        name = Smilies::ALIASES[token]
        pieces << (name ? smiley(token, name) : literal(token))
      end
      offset = match.end(0)
    end
    pieces << literal(raw[offset..])
    safe_join(pieces)
  end

  def smiley(token, name)
    return literal(token) unless smileys_enabled?

    tag.span("", class: "smiley face-#{Smilies::IDS.fetch(name)}", title: token, role: "img", aria: { label: name })
  end

  def link(url, label)
    return literal(label) unless url.to_s.bytesize.between?(1, 2048)
    return literal(label) unless url.match?(%r{\Ahttps?://[^\s\\]+\z}i)
    uri = URI.parse(url)
    return literal(label) unless uri.is_a?(URI::HTTP) && uri.host.present? && !uri.userinfo

    tag.a(literal(label), href: url, rel: "ugc nofollow noopener noreferrer")
  rescue URI::Error
    literal(label)
  end

  def spoiler(contents, title = nil)
    summary = tag.summary(literal(title.presence || "Spoiler"))
    tag.details(safe_join([summary, contents]), class: "spoiler")
  end

  def code_block(raw, language = nil)
    lang = language.to_s if language.to_s.match?(/\A[\w+#.-]{1,24}\z/)
    tag.pre(tag.code(literal(raw)), title: lang)
  end
end
