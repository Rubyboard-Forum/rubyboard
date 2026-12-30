module BoardMove
  # The operator checks the original file in the protected package. This
  # interface never outputs filenames, identities, subjects or file contents.
  class MailFileReview < PrivateFileReview
    def initialize(source)
      super(source, kind: "mail_file")
    end

    def each
      ids = ImportedMailFile.where(imported_message_id: ImportedMessage.available.select(:id)).select(:id)
      @refs.where(local_id: ids).find_in_batches(batch_size: 100) do |batch|
        files = ImportedMailFile.metadata.where(id: batch.map(&:local_id)).index_by(&:id)
        batch.each { |ref| yield summary(ref, files.fetch(ref.local_id)) }
      end
    end

    def review(original_id, action:, apply: nil)
      release = release_requested?(action)
      ApplicationRecord.transaction do
        ref = @refs.find_by!(original_id: Integer(original_id.to_s, 10))
        file = ImportedMailFile.lock.find(ref.local_id)
        letter = ImportedMessage.available.find(file.imported_message_id)
        parent = ImportReference.find_by!(source: @source, kind: "mail_item", local_id: letter.id)
        raise Invalid, "File already in requested state" unless release == file.released_at.nil?

        verify_release!(file) if release
        readers = letter.recipients.retained.order(:member_id).pluck(:member_id)
        readers << letter.sender_id if letter.sent_copy?
        raise Invalid, "No retained copies" if release && readers.empty?
        input = [@source, @receipt.checksum, action, original_id.to_s, file.id, file.lock_version, file.review_generation, file.sha256,
          file.name, file.comment, file.byte_size, parent.original_id, letter.id, letter.expires_at.to_f, readers]
        digest = Digest::SHA256.hexdigest(JSON.generate(input))
        if apply
          raise Invalid, "Review changed. Run a fresh trial." unless apply == digest && letter.expires_at > Time.current
          file.update!(released_at: release ? Time.current : nil)
        end
        result = summary(ref, file).merge(action: action, readers: readers.uniq.size, applied: !!apply)
        apply ? result : result.merge(approval: digest)
      end
    rescue ActiveRecord::RecordNotFound, ArgumentError
      raise Invalid, "Choose a retained private file from this source"
    end
  end
end
