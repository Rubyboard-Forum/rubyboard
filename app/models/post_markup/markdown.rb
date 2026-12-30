# A small, deliberately closed dialect. Delimiters can only produce the tags
# listed below. No raw HTML, embedded resources or arbitrary attributes.
class PostMarkup::Markdown < PostMarkup
  STYLES = { "**" => :strong, "__" => :strong, "*" => :em, "_" => :em, "~~" => :s, "||" => :spoiler }.freeze
  HEADINGS = %i[h3 h4 h5].freeze
  FENCE = /\A`{3}([\w+#.-]{0,24})[ \t]*\z/
  BULLET = /\A(?:([-*+])|\d{1,6}\.)[ \t]+(.+)/
  def self.inline_tokens(url_pattern)
    %r{
    #{Smilies::PATTERN} |
    \\[\\_*`\[\]~|] |
    `[^`\n]+` |
    !?\[[^\[\]\n]{1,512}\]\([^\s()]{1,2048}\) |
    #{url_pattern} |
    \*{1,3} | (?<![[:alnum:]])_{1,3} | _{1,3}(?![[:alnum:]]) | ~~ | \|\|
    }ix
  end
  TOKEN = inline_tokens(%r{https?://[^\s<>"'\[\]|*]+}i)
  UNLINKED_TOKEN = inline_tokens(LITERAL_URL)
  private_class_method :inline_tokens

  def render(source)
    parts = []
    lines = source.split("\n", -1)
    offsets = [0]
    source.each_line { |line| offsets << offsets.last + line.bytesize }
    count = lines.size
    while (line = lines.shift)
      if (fence = FENCE.match(line))
        block = []
        block << lines.shift until lines.empty? || lines.first.match?(/\A`{3}[ \t]*\z/)
        lines.shift
        parts << code_block(block.join("\n"), fence[1])
      elsif (photo = render_photo(line, offsets[count - lines.size - 1]))
        parts << photo
      elsif (heading = /\A([#]{1,3})[ \t]+(.+)/.match(line))
        parts << tag.public_send(HEADINGS.fetch(heading[1].size - 1), inline(heading[2]))
      elsif (bullet = BULLET.match(line))
        parts << list(bullet, lines)
      elsif line.start_with?("> ")
        quoted = [line.delete_prefix("> ")]
        quoted << lines.shift.delete_prefix("> ") while lines.first&.start_with?("> ")
        parts << tag.blockquote(text(quoted.join("\n")))
      else
        parts << inline(line)
        parts << "\n" unless lines.empty?
      end
    end
    safe_join(parts)
  end

  private

  def list(first, lines)
    ordered = first[1].nil?
    items = [tag.li(inline(first[2]))]
    while (item = BULLET.match(lines.first.to_s)) && item[1].nil? == ordered
      items << tag.li(inline(item[2]))
      lines.shift
    end
    ordered ? tag.ol(safe_join(items)) : tag.ul(safe_join(items))
  end

  def toggle(stack, mark, following)
    if stack.last.first == mark
      _, children = stack.pop
      content = safe_join(children)
      style = STYLES.fetch(mark)
      stack.last.last << (style == :spoiler ? spoiler(content) : tag.public_send(style, content))
    elsif stack.size < 10 && following&.match?(/\S/)
      stack << [mark, []]
    else
      stack.last.last << literal(mark)
    end
  end

  def inline(line)
    stack = [[nil, []]]
    offset = 0
    pattern = auto_links_enabled? ? TOKEN : UNLINKED_TOKEN
    while (match = pattern.match(line, offset))
      current = stack.last.last
      current << text(line[offset...match.begin(0)]) if match.begin(0) > offset
      offset = match.end(0)
      token = match[0]
      if !auto_links_enabled? && token.match?(%r{\Ahttps?://}i)
        # A terminal delimiter can still close surrounding explicit emphasis;
        # everything else in the unlinked address stays literal.
        if (mark = stack.last.first) && (ending = token.match(/#{Regexp.escape(mark)}(?=[*_~|.,;:!?)]*\z)/))
          token = token[0...ending.begin(0)]
          offset = match.begin(0) + token.length
        end
        current << literal(token.gsub(/\\([\\_*`\[\]~|])/, '\1'))
        next
      end
      if (name = Smilies::ALIASES[token])
        current << smiley(token, name)
        next
      end
      case token[0]
      when "\\" then current << literal(token[1])
      when "`" then current << tag.code(literal(token[1...-1]))
      when "!" then current << literal(token)
      when "["
        label, address = token[1...-1].split("](", 2)
        current << link(address, label)
      when "h", "H" then current << text(token)
      else
        delimiters = [token]
        if token.size == 3
          delimiters = [token.first(2), token.last]
          delimiters.reverse! if stack.last.first == token.last
        end
        delimiters.each { |mark| toggle(stack, mark, line[offset]) }
      end
    end
    stack.last.last << text(line[offset..]) if offset < line.length
    while stack.size > 1
      opener, children = stack.pop
      stack.last.last << literal(opener) << safe_join(children)
    end
    safe_join(stack.first.last)
  end
end
