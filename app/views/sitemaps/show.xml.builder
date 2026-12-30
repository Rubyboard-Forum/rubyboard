xml.instruct!
xml.sitemapindex(xmlns: "http://www.sitemaps.org/schemas/sitemap/0.9") do
  @sitemap.parts do |section, number|
    xml.sitemap { xml.loc sitemap_part_url(section, number) }
  end
end
