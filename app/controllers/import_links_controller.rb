class ImportLinksController < ApplicationController
  def show
    record = LegacyAlias.resolve!(source: params[:source], kind: params[:kind], original_id: params[:legacy_id])
    follow(record)
  end

  def legacy
    path = request.path_parameters
    if path[:legacy_script]
      # Never combine an ID in a rewritten path with a second query target.
      raise ActiveRecord::RecordNotFound unless request.query_string.empty?
      script = "/#{path[:legacy_script]}.php"
      query = path.slice(:fid, :tid, :pid, :page, :topic, :board).compact.stringify_keys
      query["action"] = path[:jump] if path[:jump]
    else
      script = request.path
      query = legacy_query
    end
    record = LegacyLink.resolve(script, query)
    jump = query["topic"]&.end_with?(".new") ? "newpost" : query["action"]
    follow(record, page: query["page"], jump: jump)
  end

  private

  # Rails merges repeated scalar parameters. Use the flat parser so duplicate
  # IDs remain detectable, including SMF's semicolon-separated parameters.
  def legacy_query
    raw = request.query_string
    raw = raw.tr(";", "&") if request.path == "/index.php"
    Rack::Utils.parse_query(raw)
  rescue ArgumentError
    raise ActiveRecord::RecordNotFound
  end

  def follow(record, page: nil, jump: nil)
    destination = case record.kind
    when "forum" then forum_path(Forum.visible_to(current_member).find(record.local_id), page: page)
    when "topic" then topic_link(record.local_id, page, jump)
    when "post" then Post.visible_to(current_member).find(record.local_id)
    when "attachment"
      file = PostAttachment.readable_by(current_member).metadata.find(record.local_id)
      post_attachment_path(file.post_id, file)
    when "image"
      photo = PostImage.where(post_id: Post.visible_to(current_member).select(:id)).select(:id, :post_id).find(record.local_id)
      post_image_path(photo.post_id, photo)
    else raise ActiveRecord::RecordNotFound
    end
    redirect_to destination, status: :found
  end

  def topic_link(id, page, jump)
    readable = Topic.visible_to(current_member)
    topic = readable.find_by(id: id) || readable.find(TopicRedirect.find(id).topic_id)
    return unread_topic_path(topic) if jump == "newpost" && current_member
    if jump == "lastpost" && (last = topic.posts.last)
      return post_path(last)
    end

    topic_path(topic, page: page)
  end
end
