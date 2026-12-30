module BoardMove
  # The ordinary signature is the only public value. An optional private
  # original may accompany a blank field or the exact shorter Rails preview.
  module SignatureRecord
    MAX_BYTES = 65_535
    PREVIEW = 160
    KIND = "member_signature".freeze

    def self.usable?(value)
      value.is_a?(String) && value.valid_encoding? && value.bytesize.between?(1, MAX_BYTES) && !value.include?("\0")
    end

    def self.original?(original, visible)
      usable?(original) && (visible == "" || (original.length > PREVIEW && visible == original[0, PREVIEW]))
    end

    def self.validate!(member)
      return unless member.key?("archived_signature")
      unless %w[active restricted unknown].include?(member["status"]) &&
          original?(member["archived_signature"], member["signature"])
        raise Invalid, "Invalid private member signature"
      end
    end

    def self.validate_history!(row)
      data = row.fetch("data")
      unless ENGINES.include?(row["engine"]) && row["table"] == KIND && row["id"] == row["member"] &&
          row["original"] == { "member" => row["id"] } && !row.key?("expires") &&
          data.keys.sort == %w[baseline original] && usable?(data["original"]) &&
          data["baseline"].is_a?(String) && /\A[a-f0-9]{64}\z/.match?(data["baseline"])
        raise Invalid, "Invalid protected signature"
      end
    end
  end
end
