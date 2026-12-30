xml.instruct!
xml.urlset(xmlns: "http://www.sitemaps.org/schemas/sitemap/0.9") do
  if @include_index
    xml.url { xml.loc root_url }
    xml.url { xml.loc faq_url }
  end
  @ids.each do |id|
    xml.url { xml.loc(@section == "forums" ? forum_url(id) : topic_url(id)) }
  end
end
