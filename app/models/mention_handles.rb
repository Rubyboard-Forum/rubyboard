class MentionHandles
  # Only an isolated handle at the start of a word is an address. Never take
  # a prefix of a longer name or the domain of an email address.
  HANDLE = /(?:\A|[\s(\[{"'“‘])@([a-zA-Z0-9][a-zA-Z0-9_.-]{1,23})(?![[:alnum:]_@-]|\.[\w.-])/
  MAX_PER_POST = 20

  def self.from(post)
    return [] unless post.body.include?("@")

    fragment = Nokogiri::HTML5.fragment(PostMarkup.render(post.body, post.markup).to_s)
    fragment.css("blockquote, pre, code, a, details").each { |node| node.content = " " }
    fragment.css("li, h3, h4, h5, br").each { |node| node.after("\n") }
    fragment.text.scan(HANDLE).flatten.map { |name| name.downcase.sub(/[.]+\z/, "") }
      .uniq.first(MAX_PER_POST)
  end
end
