require "base64"

# Original files are encrypted, downloaded under generated names and
# rechecked before release. Each subclass supplies its own access scope.
module ImportedPrivateFile
  extend ActiveSupport::Concern

  class Invalid < BoardMove::Invalid; end

  included do
    encrypts :name, :comment, :sha256, :encoded_data
    attr_readonly :name, :comment, :sha256, :encoded_data, :byte_size, :created_at
    scope :released, -> { where.not(released_at: nil) }
  end
  METADATA = %i[id name byte_size comment sha256 created_at released_at lock_version download_count].freeze

  class_methods do
    def store!(parent, name:, bytes:, comment: nil, created_at: Time.current, download_count: 0)
      unless bytes.is_a?(String) && bytes.bytesize.between?(1, BoardMove::Package::MAX_ATTACHMENT)
        raise Invalid, "Invalid private file size"
      end
      unless comment.nil? || (comment.is_a?(String) && comment.valid_encoding? && comment.bytesize <= 65_535)
        raise Invalid, "Invalid private file comment"
      end

      transaction do
        MediaBudget.check!(bytes.bytesize)
        create!(**parent, name: display_name(name), comment: comment, created_at: created_at,
          sha256: Digest::SHA256.hexdigest(bytes), byte_size: bytes.bytesize, encoded_data: Base64.strict_encode64(bytes),
          download_count: download_count)
      end
    end

    def display_name(name)
      raise Invalid, "Invalid private filename" unless name.is_a?(String) && name.valid_encoding?
      label = name.split(/[\\\/]/).last.to_s.gsub(/[[:cntrl:]\u200e\u200f\u202a-\u202e\u2066-\u2069]/, "").strip
      raise Invalid, "Private filename too long" if label.bytesize > 1024
      label.blank? || %w[. ..].include?(label) ? "attachment.bin" : label
    end
  end

  def verified_bytes
    # Verify encrypted labels too before exposing any part of the file.
    slice(:name, :comment)
    bytes = Base64.strict_decode64(encoded_data)
    return bytes if bytes.bytesize == byte_size && Digest::SHA256.hexdigest(bytes) == sha256
    raise Invalid, "Private file failed verification"
  rescue ArgumentError, TypeError, ActiveRecord::Encryption::Errors::Base
    raise Invalid, "Private file failed verification"
  end
end
