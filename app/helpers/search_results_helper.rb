module SearchResultsHelper
  # Show the part of a long post that matched, while retaining the same
  # spoiler-safe plain text used by other excerpts.
  def search_excerpt(post, query)
    text = PostMarkup.excerpt(post.body, post.markup, **post.rendering_options)
    words = query.to_s.scan(/[[:alnum:]]+/).uniq
    match = Regexp.new(Regexp.union(words).source, Regexp::IGNORECASE).match(text) unless words.empty?
    start = [match&.begin(0).to_i - 70, 0].max
    excerpt = text[start, 220].to_s
    "#{start.positive? ? '…' : ''}#{excerpt}#{start + 220 < text.length ? '…' : ''}"
  end
end
