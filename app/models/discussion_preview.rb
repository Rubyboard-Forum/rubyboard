# Collect a short inventory while the importer rehearses its writes. The
# preview never holds message bodies or a second copy of the upload.
class DiscussionPreview
  Row = Struct.new(:forum, :topics, :posts)
  MAX_FORUMS = 12

  attr_reader :rows

  def initialize
    @rows = []
  end

  def record(row)
    case row.fetch("type")
    when "forum"
      @forum = Row.new(row.fetch("name"), 0, 0)
      rows << @forum if rows.length < MAX_FORUMS
    when "topic"
      @forum.topics += 1
    when "post"
      @forum.posts += 1
    end
  end
end
