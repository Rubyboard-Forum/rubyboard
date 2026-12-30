require "digest"

# A room has a different transcript for each reader. Use the same query for
# the validator and the HTML, including lines that fall out of the 24h window.
class ChatTranscript
  Line = Data.define(:id, :member_id, :name, :body, :created_at)

  attr_reader :etag

  def initialize(room, reader)
    @rows = ChatLine.for_reader(room, reader).joins(:member)
      .pluck(:id, :member_id, "members.name", :body, :created_at).reverse

    # Delete controls, names, times and language can change without anyone
    # sending a message. The validator carries no authority to read a room.
    context = [room.id, room.revision, reader.id, reader.staff?, I18n.locale, Time.zone.name]
    digest = Digest::SHA256.hexdigest(JSON.generate([context, @rows]))
    @etag = %(W/"#{digest}")
  end

  def lines
    @lines ||= @rows.map { |row| Line.new(*row) }
  end
end
