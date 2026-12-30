require "cgi"
require_relative "forum_rule_record"

module BoardMove
  # Only receives a reviewed, plain presentation. Never pass an original
  # parser payload to a second board, even on moves between equal versions.
  class NativeRulePresentation
    def initialize(engine)
      @engine = engine
    end

    def fields(proposed)
      return unless ForumRuleRecord.valid_presentation?(proposed)
      mode, title, body, link = proposed.values_at("mode", "title", "body", "link")
      fields = case @engine
      when "mybb18" then mybb(mode, title, body)
      when *ForumRuleRecord::PHPBB then phpbb(mode, title, body, link)
      end
      fields if ForumRuleRecord.original?(@engine, fields)
    end

    private

    def plain(text)
      # PHP treats the literal '0' as an absent rule. Older installations
      # have 3-byte UTF-8 columns even when the connection is utf8mb4.
      return "&#48;" if text == "0"
      CGI.escapeHTML(text).gsub(/[\u{10000}-\u{10ffff}\r]/u) { |c| "&##{c.ord};" }
    end

    def mybb(mode, title, body)
      kind = { "forum" => 1, "page" => 2, "compose" => 3 }[mode]
      return unless kind
      # Stock MyBB forces HTML, MyCode, automatic URLs and smileys on.
      # Character references keep the reviewed text out of all four
      # parsers. Never truncate an expanded rule to fit a text column.
      literal = body.gsub(/[^ \t\n]/u) { |c| "&##{c.ord};" }
      { "rulestitle" => plain(title), "rules" => literal, "rulestype" => kind }
    end

    def phpbb(mode, title, body, link)
      text = url = ""
      case mode
      when "inline"
        text = plain(title.empty? ? body : "#{title}\n#{body}")
        # s9e decodes &#48; before phpBB checks for a nonempty rendered
        # rule. Keep the legacy plain path for that one PHP-false value.
        if %w[phpbb32 phpbb33].include?(@engine) && text != "&#48;"
          # s9e's plain-text representation, with no executable rich tags.
          text = "<t>#{text.gsub("\n", "<br/>\n")}</t>"
        end
      when "link"
        return unless title.empty? && (url = phpbb_url(link))
      else
        return
      end
      { "forum_rules" => text, "forum_rules_link" => url, "forum_rules_uid" => "",
        "forum_rules_bitfield" => "", "forum_rules_options" => 0 }
    end

    # A conservative ASCII subset of phpBB's get_preg_expression('url').
    # The stock template interpolates this value into a quoted href.
    def phpbb_url(link)
      return unless ForumRuleRecord.valid_link?(link) && URI.parse(link).host.match?(/\A[A-Za-z0-9.-]+\z/)
      return unless link.match?(%r{\A(?:[A-Za-z0-9._~!$&()*+,;=:@/?#-]|%[0-9a-fA-F]{2})+\z})
      escaped = link.gsub("&", "&amp;")
      escaped if escaped.bytesize <= 255 && CGI.unescapeHTML(escaped) == link
    end
  end
end
