module PostCitationsHelper
  def citation_renderer(citations)
    return if citations.blank?

    ->(offset, author) do
      target = citations[offset]
      link_to(author, post_path(target), title: t("ui.quoted_post")) if target
    end
  end
end
