class Avatar < ApplicationRecord
  belongs_to :member

  def self.replace!(member, upload)
    check_uploads_open!
    jpeg, animation = AvatarImage.convert!(upload)
    change_for(member) do |owner|
      check_uploads_open!
      photo = find_or_initialize_by(member_id: owner.id)
      ImportedImageOriginal.where(avatar_id: photo.id).delete_all if photo.persisted?
      old_size = photo.jpeg_data.to_s.bytesize + photo.animation_data.to_s.bytesize
      MediaBudget.check!(jpeg.bytesize + animation.to_s.bytesize - old_size)
      photo.update!(jpeg_data: jpeg, animation_data: animation)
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
  def self.public_image!(member_id, version, motion:)
    members = Member.directory.unsuspended.where(id: member_id, avatar_version: version)
      .where.not(password_digest: [nil, ""])
    visible = joins(:member).merge(members)
    if motion
      jpeg, webp = visible.pick(:jpeg_data, :animation_data)
      if webp
        raise ActiveRecord::RecordNotFound unless AvatarImage.animation?(webp)
        return [webp, "webp"]
      end
    else
      jpeg = visible.pick(:jpeg_data)
    end
    raise ActiveRecord::RecordNotFound unless jpeg&.start_with?(BoardImage::JPEG_HEADER) && jpeg.end_with?(BoardImage::JPEG_END)
    [jpeg, "jpeg"]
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
    raise BoardImage::Invalid, I18n.t("ui.uploads_readonly") if BoardSetting.current.read_only?
  end

  private_class_method :change_for, :check_uploads_open!
end
