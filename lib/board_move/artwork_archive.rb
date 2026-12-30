module BoardMove
  class ArtworkArchive
    def self.export(package)
      budget = ArtworkRecord::Budget.new
      ForumArtwork.find_each(batch_size: 20) do |art|
        original = art.original
        budget.accept!(art.fields, original)
        package.image("artwork", original, **art.fields)
        art.variants.find_each(batch_size: 10) do |variant|
          alternate = variant.original
          budget.accept!({ "type" => "artwork_variant", "smiley" => art.id, "smiley_set" => variant.smiley_set }, alternate)
          package.image("artwork_variant", alternate, smiley: art.id, smiley_set: variant.smiley_set)
        end
      end
      ForumArtworkLink.find_each do |link|
        package.add("artwork_link", kind: link.topic_id ? "topic" : "post",
          target: link.topic_id || link.post_id, icon: link.forum_artwork_id)
      end
    end

    def initialize(package, source, forums)
      @package, @source, @forums = package, source, forums
      @budget = ArtworkRecord::Budget.new
      @art = {}
    end

    def add(row)
      case row.fetch("type")
      when "artwork_variant" then add_variant(row)
      when "artwork_link" then link(row)
      else
        fields = ArtworkRecord.validate!(row)
        bytes = @package.bytes(row)
        @budget.accept!(fields, bytes)
        forum_id = @forums.fetch(fields["forum"]) unless fields["forum"].zero?
        icon = ForumArtwork.create!(source: @source, original_id: fields["id"], kind: fields["kind"],
          label: fields["label"], codes: fields["codes"], position: fields["position"], visible: fields["visible"],
          forum_id: forum_id, picker_row: fields["row"], popup: fields.fetch("popup", false), smiley_set: fields["smiley_set"],
          original: bytes, preview: ArtworkImage.new(bytes).png)
        @art[fields.values_at("kind", "id")] = [icon.id, icon.smiley_set, forum_id]
      end
    end

    private

    def add_variant(row)
      id, set = ArtworkRecord.variant!(row)
      art, primary = @art.fetch(["smiley", id])
      raise Invalid, "Invalid smiley set" if primary.nil? || set == primary
      bytes = @package.bytes(row)
      @budget.accept!(row, bytes)
      ArtworkImage.new(bytes)
      ForumArtworkVariant.create!(forum_artwork_id: art, original: bytes, smiley_set: set)
    end

    def link(row)
      kind, target, icon = ArtworkRecord.link!(row)
      art, _, scope = @art.fetch(["icon", icon])
      id = ImportReference.find_by!(source: @source, kind: kind, original_id: target).local_id
      if scope
        topic = kind == "topic" ? Topic.find(id) : Post.find(id).topic
        raise Invalid, "Icon belongs to another forum" unless scope == topic.forum_id
      end
      ForumArtworkLink.create!(forum_artwork_id: art, "#{kind}_id" => id)
    end
  end
end
