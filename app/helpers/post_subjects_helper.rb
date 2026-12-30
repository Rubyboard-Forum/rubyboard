module PostSubjectsHelper
  def post_subject(post, topic)
    return unless post.has_attribute?(:subject)

    subject = post.subject.to_s.strip
    return if subject.blank? || subject == topic.title.strip

    tag.p subject, class: "post-subject", dir: "auto"
  end
end
