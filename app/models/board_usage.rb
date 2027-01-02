# All measurements are aggregates. Do not fetch media, names or message bodies.
class BoardUsage
  def initialize
    @photos = PostImage.sum("length(jpeg)")
    @photos += DraftPhoto.sum("byte_size + thumbnail_size") if DraftPhoto.table_exists?
    @avatars = Avatar.sum("length(jpeg_data) + coalesce(length(animation_data), 0)")
    @attachments = PostAttachment.sum(:byte_size) + ImportedMailFile.sum(:byte_size) +
      DraftFile.sum(:byte_size) + ImportedHistory.file_bytes
    @originals = ImportedImageOriginal.sum(:byte_size)
    @artwork = ForumArtwork.sum("byte_size + length(preview)") + ForumArtworkVariant.sum(:byte_size)
    @artwork += ThemeImage.sum("length(data)") if ThemeImage.table_exists?
  end

  attr_reader :photos, :avatars, :attachments, :originals, :artwork
  def media = photos + avatars + attachments + originals + artwork

  def database
    ApplicationRecord.with_connection do |db|
      if db.adapter_name == "PostgreSQL"
        db.select_value("SELECT pg_database_size(current_database())").to_i
      else
        db.select_value("PRAGMA page_size").to_i * db.select_value("PRAGMA page_count").to_i
      end
    end
  end

  def retries = AlertMail.where("failures > 0").count

  def latest_snapshot
    return unless Rails.env.production?
    directory = Pathname.new(ENV.fetch("RUBYBOARD_DATA")).join("backups")
    return if directory.symlink?

    directory.glob("*.rbs").filter_map do |path|
      stat = path.lstat
      stat.mtime if stat.file?
    rescue Errno::ENOENT
      # Rotation can remove a file between the listing and the stat call.
      next
    end.max&.utc
  end
end
