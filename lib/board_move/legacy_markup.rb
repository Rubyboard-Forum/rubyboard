module BoardMove
  # Only translate quote headers understood by the source applications.
  # Imported code examples and escaped/literal tags must stay byte-for-byte.
  module LegacyMarkup
    MARKERS = %r{\\[\\\[]|\[(?:/?code(?:=[^\[\]\r\n]{1,120})?|quote(?:=|[ \t]+author=)[^\[\]\r\n]{1,2048})\]}i
    PHPBB = /\A\[quote(?:=|[ \t]+author=)(?:"((?:\\.|[^"\\])+)"|'((?:\\.|[^'\\])+)'|([^\s"']+))(?:[ \t]+(?:post_id|time|user_id)=\d+)+\]\z/i
    MYBB = /\A\[quote=(?:"([^"\r\n]+)"|'([^'\r\n]+)')(?:\s+(?:pid|dateline)='\d+')+\]\z/i
    SMF = /\A\[quote[ \t]+author=(.+?)(?:\s+link=[^\s\]]+)?(?:\s+date=\d+)?\]\z/i

    def self.normalize(text, engine)
      return text unless text.match?(/\[quote/i)
      pattern = if engine.start_with?("smf")
        SMF
      elsif engine.start_with?("phpbb")
        PHPBB
      elsif engine == "mybb18"
        MYBB
      else
        return text
      end
      code = false
      delta = 0
      text.gsub(MARKERS) do |tag|
        start = Regexp.last_match.byteoffset(0).first
        if tag.match?(%r{\A\[/code\]\z}i)
          code = false
          tag
        elsif code
          tag
        elsif tag.match?(/\A\[code(?:=|\])/i)
          code = true
          tag
        elsif (match = pattern.match(tag))
          name = match.captures.compact.first
          name = name.gsub(/\\(["'\\])/) { Regexp.last_match[1] } if pattern == PHPBB
          header = "[quote=#{name}]"
          yield start, start + delta if block_given?
          delta += header.bytesize - tag.bytesize
          header
        else
          tag
        end
      end
    end
  end
end
