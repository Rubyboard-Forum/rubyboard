require "digest"
require_relative "artwork_image"
require_relative "phpbb_artwork"
require_relative "mybb_artwork"
require_relative "smf_artwork"
require_relative "smf_icon_links"
require_relative "artwork_originals"

module BoardMove
  # The files, the definitions in PHP and the icon references on posts
  # are separate. Compare all three before reusing a destination entry.
  class NativeArtwork
    Entry = Struct.new(:fields, :bytes, :variants, :path, keyword_init: true) do
      def key = fields.values_at("kind", "id")

      def signature
        parts = variants.sort.map { |name, data| [name, Digest::SHA256.hexdigest(data)] }
        Digest::SHA256.hexdigest(JSON.generate([fields.sort, path, Digest::SHA256.hexdigest(bytes), parts]))
      end

      def match_key
        [fields["kind"], fields["codes"], fields["forum"], Digest::SHA256.hexdigest(bytes)]
      end
    end

    attr_reader :approval_input

    def initialize(db, engine, media, issue:)
      @db, @engine, @media, @issue = db, engine, media, issue
      @adapter = case engine
      when "mybb18" then MybbArtwork
      when "smf20", "smf21" then SmfArtwork
      when "phpbb30", "phpbb31", "phpbb32", "phpbb33" then PhpbbArtwork
      else raise Invalid, "Unsupported artwork engine"
      end
    end

    def export(package, history:, forums:, posts:, topics:)
      return unless option?("PRESERVE_ARTWORK")
      reader = adapter
      entries = catalog(reader, forums)
      pairs = smf_icons
      pairs&.recover(history, entries, posts: posts, topics: topics)
      ArtworkOriginals.new(history, @issue).recover(entries)
      final = ArtworkRecord::Budget.new
      entries.each_value do |entry|
        final.accept!(entry.fields, entry.bytes)
        package.image("artwork", entry.bytes, **entry.fields)
        entry.variants.each do |name, bytes|
          final.accept!({ "type" => "artwork_variant", "smiley" => entry.fields["id"], "smiley_set" => name }, bytes)
          package.image("artwork_variant", bytes, smiley: entry.fields["id"], smiley_set: name)
        end
      end
      reader.links(posts: posts, topics: topics) do |kind, target, icon|
        unless entries.key?(["icon", icon])
          notice(target, "Linked icon unreadable. Keep the source backup")
          next
        end
        icon = pairs.original(kind, target, icon) if pairs
        package.add("artwork_link", kind: kind, target: target, icon: icon) if icon
      end
    end

    def apply(package, history:, forums:, posts:, topics:)
      restore = option?("RESTORE_ARTWORK")
      return if %w[artwork artwork_link artwork_variant].none? { |kind| package.counts[kind].positive? }
      unless restore
        return notice(0, "Artwork retained only in the transfer. Review RESTORE_ARTWORK before installing")
      end
      writer = adapter
      current = catalog(writer, forums.values.to_set)
      @approval_input = ["artwork", current.values.map(&:signature).sort, []]
      existing = current.values.group_by(&:match_key)
      icons = {}
      installed = {}
      package_entries(package, forums).each_value do |entry|
        # Match aliases as well as bytes. Several stock smiles share a GIF.
        same = existing.fetch(entry.match_key, []).find do |item|
          item.fields.except("id") == entry.fields.except("id") && item.variants == entry.variants
        end
        if same
          existing[entry.match_key].delete(same)
          native = same.fields.fetch("id")
        else
          native, paths = install(writer, entry, package)
          installed[entry.key] = [entry, paths] if native
        end
        icons[entry.fields.fetch("id")] = native if entry.fields["kind"] == "icon"
      end
      unless installed.empty?
        after = catalog(adapter, forums.values.to_set)
        if history.prepared?
          ArtworkOriginals.new(history, @issue).save(installed.values, after)
        else
          notice(0, "Keep the source package for exact artwork bytes. No protected destination history")
        end
        notice(0, "Refresh the native smiley and icon caches and verify posting controls before reopening")
      end
      pairs = smf_icons
      targets = Set.new
      package.each do |row|
        next unless row["type"] == "artwork_link"
        kind, target, icon = ArtworkRecord.link!(row)
        raise Invalid, "Duplicate icon assignment" unless targets.add?([kind, target])
        id = (kind == "post" ? posts : topics).fetch(target)
        if icons.fetch(icon)
          writer.link(kind: kind, target: id, icon: icons.fetch(icon)) do |post, topic, native_icon|
            pairs.request(post, topic, kind, native_icon)
          end
        else
          notice(target, "Target icon could not be installed. Reference kept in the source package")
        end
      end
      pairs&.save(history, after || current)
    end

    private

    def smf_icons
      SmfIconLinks.new(@db, @engine, issue: @issue) if @adapter == SmfArtwork
    end

    def option?(name)
      value = ENV.fetch(name, "no")
      raise Invalid, "Use #{name}=yes or no" unless %w[yes no].include?(value)
      raise Invalid, "Set MEDIA_ROOT for board artwork" if value == "yes" && ENV["MEDIA_ROOT"].to_s.empty?
      value == "yes"
    end

    def adapter = @adapter.new(@db, @engine, issue: @issue)
    def notice(id, reason) = @issue.call("artwork", id, reason)

    def catalog(reader, forums)
      budget = ArtworkRecord::Budget.new
      entries = {}
      reader.catalog(forums: forums) do |data, path, alternatives|
        begin
          fields = ArtworkRecord.validate!(data)
          bytes = @media.artwork_bytes(path, fields["kind"])
          ArtworkImage.new(bytes)
        rescue Invalid
          notice(data["id"], "Missing, unsupported or unsafe artwork omitted. Inspect the offline clone")
          next
        end
        budget.accept!(fields, bytes)
        variants = {}
        if @engine.start_with?("smf") && fields["kind"] == "smiley"
          fields["smiley_set"] = path.split("/").fetch(1)
          ArtworkRecord.validate!(fields)
          Array(alternatives).each do |filename|
            begin
              extra = @media.artwork_bytes(filename, "smiley")
              ArtworkImage.new(extra)
            rescue Invalid
              notice(fields["id"], "Missing or unreadable alternate smiley omitted")
              next
            end
            set = filename.split("/").fetch(1)
            raise Invalid, "Repeated default smiley set" if set == fields["smiley_set"]
            budget.accept!({ "type" => "artwork_variant", "smiley" => fields["id"], "smiley_set" => set }, extra)
            variants[set] = extra
          end
        end
        entry = Entry.new(fields: fields, bytes: bytes, variants: variants, path: path)
        entries[entry.key] = entry
      end
      entries
    end

    def package_entries(package, forums)
      budget = ArtworkRecord::Budget.new
      entries = {}
      package.each do |row|
        case row["type"]
        when "artwork"
          fields = ArtworkRecord.validate!(row)
          fields["forum"] = forums.fetch(fields["forum"]) unless fields["forum"].zero?
          bytes = package.bytes(row)
          budget.accept!(fields, bytes)
          entry = Entry.new(fields: fields, bytes: bytes, variants: {})
          entries[entry.key] = entry
        when "artwork_variant"
          id, set = ArtworkRecord.variant!(row)
          entry = entries.fetch(["smiley", id])
          raise Invalid, "Ambiguous smiley variant" if !entry.fields["smiley_set"] || entry.fields["smiley_set"] == set
          extra = package.bytes(row)
          budget.accept!(row, extra)
          ArtworkImage.new(extra)
          entry.variants[set] = extra
        end
      end
      entries
    end

    def install(writer, entry, package)
      fields = entry.fields
      key = Digest::SHA256.hexdigest(JSON.generate([package.approval, *entry.key]))
      image = ArtworkImage.new(entry.bytes)
      paths = []
      # The canonical record already carries the destination forum ID.
      # Do not let an unrelated native forum supply the scope.
      scope = fields["forum"]
      mapping = scope.zero? ? {} : { scope => scope }
      # Early phpBB versions have no icon labels. Keep the empty source
      # field in ArtworkOriginals and name only the installed image.
      if @adapter != PhpbbArtwork && fields["kind"] == "icon" && fields["label"].empty?
        fields = fields.merge("label" => "Imported icon #{fields.fetch('id')}")
        notice(fields["id"], "The destination needs an icon name. Assigned a numbered label")
      end
      native = writer.install(fields, forums: mapping, filename: "rb#{key[0, 16]}.png", width: image.width, height: image.height) do |path|
        set = path.split("/")[1] if path.start_with?("Smileys/")
        rendered = entry.variants.key?(set) ? ArtworkImage.new(entry.variants[set]) : image
        @media.write_artwork(path, fields["kind"], rendered)
        paths << path
        @approval_input.last << [path, Digest::SHA256.hexdigest(rendered.png)]
      end
      raise Invalid, "Artwork file and definition disagree" unless !!native == paths.any?
      [native, paths]
    end
  end
end
