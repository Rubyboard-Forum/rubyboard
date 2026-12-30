xml.instruct!
xml.rss(version: "2.0") do
  xml.channel do
    xml.title board_config.name
    xml.link root_url
    xml.description "Latest public posts on #{board_config.name}"
    @posts.each do |post|
      xml.item do
        xml.title post.topic.title.gsub(/[[:cntrl:]\uFFFE\uFFFF]/, " ")
        xml.link post_url(post)
        xml.guid post_url(post), isPermaLink: "true"
        xml.pubDate post.created_at.utc.rfc2822
      end
    end
  end
end
