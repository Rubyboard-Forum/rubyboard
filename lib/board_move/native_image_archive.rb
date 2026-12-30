require "digest"
require_relative "protected_image"
require_relative "native_image_identity"

module BoardMove
  # The PHP forum can serve only its processed file. A source file may
  # contain EXIF and other private metadata. Return it solely to an offline
  # transfer whose current image still occupies the verified native slot.
  class NativeImageArchive
    def initialize(db, engine, issue:)
      @enabled = BoardMove.preserve_image_originals?
      @identity = NativeImageIdentity.new(db, engine, mode: self.class::MODE) if enabled?
      @issue = issue
    end

    def enabled? = @enabled

    class Writer < NativeImageArchive
      MODE = :write

      def save(history, kind:, id:, owner:, bytes:, rendered:, caption: nil, rendered_caption: nil)
        return unless enabled?
        binding = @identity.fingerprint(kind: kind, id: id, owner: owner)
        raise Invalid, "Cannot verify the destination #{kind} for original file retention" unless binding
        history.save_image_original(kind: kind, id: id, owner: owner, bytes: bytes, rendered: rendered, binding: binding,
          caption: caption, rendered_caption: rendered_caption)
      end
    end

    class Reader < NativeImageArchive
      MODE = :read
      Entry = Data.define(:sequence, :header)
      private_constant :Entry

      def initialize(...)
        super
        @index = {}
      end

      # Save the authenticated sequence number, never the image bytes.
      def register(header, sequence)
        unless enabled?
          report(header, "Original remains encrypted. Review PRESERVE_IMAGE_ORIGINALS before returning")
          return
        end
        key = header.fetch("data").values_at("kind", "id")
        (@index[key] ||= []) << Entry.new(sequence, header)
      end

      def recover(history, kind, current, attrs)
        return current if @index.empty?
        id = attrs.fetch(kind == "avatar" ? :member : :id)
        entries = @index.delete([kind, id])
        return current unless entries

        owner = attrs.fetch(kind == "avatar" ? :member : :post)
        fingerprint = @identity.fingerprint(kind: kind, id: id, owner: owner)
        rendered = Digest::SHA256.hexdigest(current)
        matches = entries.select do |entry|
          data = entry.header.fetch("data")
          data["owner"] == owner && data["rendered"] == rendered && data["binding"] == fingerprint
        end
        match = matches.first if matches.one?
        entries.each do |entry|
          next if entry.equal?(match)
          report(entry.header, "Original withheld because the current image, owner or file identity changed or was ambiguous")
        end
        return current unless match

        records = history.image_records(match.sequence, match.header.dig("data", "parts"))
        original = nil
        ProtectedImage.each_image(records) do |header, bytes|
          raise Invalid, "Original image record changed during export" if original || header != match.header
          original = bytes
        end
        raise Invalid, "Missing original image bytes" unless original
        # Some engines show a generated filename in place of a caption.
        # An owner who renamed it on the PHP forum keeps the newer text.
        data = match.header.fetch("data")
        if data.key?("caption")
          if attrs[:alt] == data["rendered_caption"]
            attrs[:alt] = data.fetch("caption")
          else
            @issue.call("image", id, "The native caption changed. Kept its current text")
          end
        end
        original
      end

      def finish
        @index.each_value do |entries|
          entries.each { |entry| report(entry.header, "Original withheld because the native file was absent or excluded") }
        end
        @index.clear
      end

      private

      def report(header, message)
        @issue.call("image_original", header.fetch("id"), "#{header.dig("data", "kind")}: #{message}")
      end
    end
  end
end
