module BoardMove
  # Review source checksums without disclosing the stored file labels or data.
  class PrivateFileReview
    def initialize(source, kind:)
      @source = source
      @receipt = MoveReceipt.find_by(source: source)
      raise Invalid, "No private move receipt for that source" unless @receipt
      @refs = ImportReference.where(source: source, kind: kind)
    end

    private

    def release_requested?(action)
      raise Invalid, "Choose release or hold" unless %w[release hold].include?(action)
      action == "release"
    end

    def verify_release!(file)
      bytes = file.verified_bytes
      if AttachmentSafety.active_file?(file.name, bytes)
        raise Invalid, "Active or executable file must stay on hold"
      end
    end

    def summary(ref, file)
      { file_id: ref.original_id, bytes: file.byte_size, sha256: file.sha256, released: file.released_at.present? }
    end
  end
end
