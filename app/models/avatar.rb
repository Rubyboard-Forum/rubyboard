class Avatar < ApplicationRecord
  belongs_to :member

  def self.replace!(member, upload)
    check_uploads_open!
    unless upload.is_a?(ActionDispatch::Http::UploadedFile)
      raise BoardImage::Invalid, "Choose a JPEG or PNG file to upload."
    end

    jpeg = BoardImage.process!(upload, avatar: true)
    change_for(member) do |owner|
      check_uploads_open!
      photo = find_or_initialize_by(member_id: owner.id)
      ImportedImageOriginal.where(avatar_id: photo.id).delete_all if photo.persisted?
      MediaBudget.check!(jpeg.bytesize - photo.jpeg_data.to_s.bytesize)
      photo.update!(jpeg_data: jpeg)
      owner.update!(avatar_version: SecureRandom.hex(12))
    end
  end

  def self.remove!(member)
    change_for(member) do |owner|
      where(member_id: owner.id).delete_all
      owner.update!(avatar_version: nil)
    end
  end

  # Match the version and read its bytes together. An old link must never
  # serve a replacement photo, even if an upload finishes during this request.
  def self.public_jpeg!(member_id, version)
    members = Member.directory.unsuspended.where(id: member_id, avatar_version: version)
      .where.not(password_digest: [nil, ""])
    data = joins(:member).merge(members).pick(:jpeg_data)
    raise ActiveRecord::RecordNotFound unless data&.start_with?("\xff\xd8".b) && data.end_with?("\xff\xd9".b)
    data
  end

  def self.change_for(member)
    uncached do
      transaction do
        owner = Member.lock.find(member.id)
        raise ForumWrite::Forbidden unless owner.login_allowed?
        yield owner
      end
    end
  end

  def self.check_uploads_open!
    raise BoardImage::Invalid, "Avatar uploads are paused while the board is read-only." if BoardSetting.current.read_only?
  end

  private_class_method :change_for, :check_uploads_open!
end
