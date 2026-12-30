require "strscan"

class PostMarkup::Bbcode < PostMarkup
  MAX_DEPTH = 12
  TOKEN = %r{\[(/?)([a-z]{1,20}|\*)(?:=([^\[\]\r\n]{1,2048}))?\]}i
  INLINE = { "b" => :strong, "i" => :em, "s" => :s, "u" => :u }.freeze
  TEXT_TOKEN = /(?:[^\[\n&\\]|&(?!\[\])|\\(?![\\\[]))+\n?|\n/
  UNLINKED_TEXT_TOKEN = /(?:(?!https?:\/\/)(?:[^\[\n&\\]|&(?!\[\])|\\(?![\\\[])))+\n?|\n/i
  CLOSING = { "code" => %r{\[/code\]}i, "url" => %r{\[/url\]}i }.freeze
  class Malformed < StandardError; end

  def render(source)
    @input = StringScanner.new(source)
    contents
  end

  def quote_offsets(source)
    @quote_offsets = []
    render(source)
    @quote_offsets
  end

  private

  def contents(parent = nil, depth = 0)
    parts = []
    items = [] if parent == "list"
    raise Malformed if items && !@input.scan(/\s*\[\*\]/)

    until @input.eos?
      start = @input.pos
      if !parent && @input.bol? && (photo = @input.scan(/#{PHOTO_TOKEN}(?:\n|\z)/))
        parts << (render_photo(photo, start) || literal(photo))
      elsif !parent && @input.bol? && (lines = @input.scan(/(?:> [^\n]*(?:\n|\z))+/))
        parts << tag.blockquote(text(lines.gsub(/^> /, "").chomp))
      elsif !auto_links_enabled? && (address = unlinked_address(parent))
        parts << address
      elsif (escaped = @input.scan(/\\[\\\[]/))
        parts << literal(escaped[1])
      elsif (shortcut = @input.scan(Smilies::PATTERN))
        parts << smiley(shortcut, Smilies::ALIASES.fetch(shortcut))
      elsif (token = @input.scan(TOKEN))
        closing, name, argument = @input[1], @input[2].downcase, @input[3]
        if closing.present? && name == parent && !argument
          return safe_join(parts) unless items
          return safe_join(items << tag.li(safe_join(parts)))
        elsif items && token == "[*]"
          items << tag.li(safe_join(parts))
          parts = []
        elsif closing.present?
          parts << literal(token)
        else
          parts << element(token, name, argument, depth + 1)
        end
      else
        parts << text(@input.scan(auto_links_enabled? ? TEXT_TOKEN : UNLINKED_TEXT_TOKEN) || @input.getch)
      end
    end

    raise Malformed if parent
    safe_join(parts)
  rescue Malformed
    # Keep earlier blocks intact. Never rescan a partially matched group.
    raise if parent
    @quote_offsets&.reject! { |offset| offset >= start }
    safe_join(parts << literal(@input.string.byteslice(start..)))
  end

  def unlinked_address(parent)
    start = @input.pos
    address = @input.scan(LITERAL_URL)
    return unless address

    # A surrounding formatting group may close immediately after a URL.
    # Otherwise bracketed punctuation inside the URL remains literal.
    closing = parent == "list" ? /\[\/list\]|\[\*\]/i : /\[\/#{Regexp.escape(parent.to_s)}\]/i if parent
    if closing && (ending = closing.match(address))
      address = address[0...ending.begin(0)]
      @input.pos = start + address.bytesize
    end
    literal(address.gsub(/\\([\\\[])/, '\1'))
  end

  def element(token, name, argument, depth)
    raise Malformed if depth > MAX_DEPTH
    option = argument&.strip&.sub(/\A(["'])(.*)\1\z/, '\2')
    case name
    when *INLINE.keys
      return literal(token) if argument
      tag.public_send(INLINE.fetch(name), contents(name, depth))
    when "quote"
      if option.present?
        # StringScanner counts bytes even for multibyte names and prefixes.
        offset = @input.pos - token.bytesize
        @quote_offsets << offset if @quote_offsets
        author = tag.cite(@quote_link&.call(offset, option) || literal(option))
      end
      tag.blockquote(safe_join([author, contents(name, depth)].compact))
    when "spoiler"
      spoiler(contents(name, depth), option)
    when "list"
      return literal(token) unless option.nil? || option == "1"
      items = contents(name, depth)
      option ? tag.ol(items) : tag.ul(items)
    when "code", "url"
      # Treat both as opaque. In particular, never put a second link in a label.
      raw = @input.scan_until(CLOSING.fetch(name))
      raise Malformed unless raw
      body = raw.delete_suffix(@input.matched)
      name == "code" ? code_block(body, option) : link(option || body.strip, body)
    else
      literal(token)
    end
  end
end
