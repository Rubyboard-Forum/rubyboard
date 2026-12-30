require "digest"
require "json"

module BoardMove
  # The same selector works on a native clone and in the Rails database.
  # The numbers always refer to the current host, never to the source site.
  class ImageRemoval
    attr_reader :kind, :id

    def initialize(selection)
      return if selection == "all"
      match = /\A(image|avatar):([1-9]\d{0,18})\z/.match(selection.to_s)
      unless match && match[2].to_i < 2**63
        raise Invalid, "Set IMAGE_ORIGINAL to image:ATTACHMENT_ID, avatar:MEMBER_ID or all"
      end
      @kind = match[1]
      @id = match[2].to_i
    end

    def remove_from_board(apply: nil)
      ImportedImageOriginal.transaction do
        fingerprint = Digest::SHA256.new
        fingerprint.update(JSON.generate(["remove originals", ApplicationRecord.connection_db_config.database, kind, id]))
        rows = bytes = 0
        # The operator can erase a corrupt or undecryptable original too.
        # Bind the trial to the encrypted rows without displaying any data.
        scope.lock.find_each(batch_size: 1) do |row|
          rows += 1
          bytes += row.byte_size
          raw = row.attributes_before_type_cast
          fingerprint.update(JSON.generate(raw.sort.map { |key, value| [key, Digest::SHA256.hexdigest(value.to_s)] }))
        end
        approval = fingerprint.hexdigest
        if apply
          raise Invalid, "Changed originals or selection. Rehearse again" unless apply == approval
          raise Invalid, "Changed image count" unless scope.delete_all == rows
        end
        { originals: rows, bytes: bytes, approval: approval }
      end
    end

    private

    def scope
      case kind
      when "image" then ImportedImageOriginal.where(post_image_id: id)
      when "avatar" then ImportedImageOriginal.where(avatar_id: Avatar.where(member_id: id).select(:id))
      else ImportedImageOriginal.all
      end
    end
  end
end
