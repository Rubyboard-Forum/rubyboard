module BoardMove
  # The native attachment, photo and original-image tables each start
  # numbering at 1. Assign an archive ID and keep each source pair in
  # the encrypted header, so removing one file cannot remove the others.
  class RemovedPostFiles
    def initialize(package)
      @package = package
      @enabled = BoardMove.preserve_hidden_files?
      @originals = @enabled && BoardMove.preserve_image_originals?
      @source_files = @enabled && BoardMove.preserve_post_files?
      @number = 0
      return if @enabled

      removed = Post.removed.select(:id)
      count = PostAttachment.where(post_id: removed).count + PostImage.where(post_id: removed).count
      if count.positive?
        @package.add("issue", kind: "history", id: 0,
          reason: "#{count} files on removed posts omitted. Review PRESERVE_HIDDEN_FILES and the history key.")
      end
    end

    def write(post, parent)
      return unless @enabled
      PostAttachment.where(post_id: post.id).find_each(batch_size: 1) do |file|
        keep(parent, file, file.name, file.verified_bytes)
      end
      PostImage.where(post_id: post.id).find_each(batch_size: 1) do |image|
        keep(parent, image, "photo-#{image.id}.jpg", image.jpeg, image.alt_text)
        next unless @originals
        original = ImportedImageOriginal.for_image(image)
        next unless original
        if (bytes = original.bytes_for(image, removed_post: post))
          keep(parent, original, "photo-#{image.id}-original.bin", bytes, image.alt_text)
        else
          @package.add("issue", kind: "history", id: 0, reason: "Original image on removed post no longer matches")
        end
      end
    end

    private

    def keep(parent, record, name, bytes, alt = nil)
      local = { "source_table" => record.class.table_name, "source_id" => record.id, "alt" => alt }
      @number += 1
      # The optional original is a second encoding of the same photo.
      downloads = record.is_a?(ImportedImageOriginal) ? 0 : record.download_count
      source_file = record.source_file if @source_files && !record.is_a?(ImportedImageOriginal)
      HiddenFile.each_record(parent: parent, id: @number, name: name, bytes: bytes, local: local, downloads: downloads, source_file: source_file) do |row|
        @package.add_history(row, preserved: true)
      end
    end
  end
end
