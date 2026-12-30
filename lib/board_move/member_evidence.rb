require_relative "account_fields"

module BoardMove
  # The destination address marks an unclaimed account. It is never a contact.
  module MemberEvidence
    KIND = "member_evidence".freeze
    PLACEHOLDER = /\Arb-[0-9a-f]{12}-[1-9][0-9]*@example\.invalid\z/

    def self.text?(value)
      value.is_a?(String) && value.valid_encoding? && value.bytesize.between?(1, 65_535) &&
        !value.include?("\0") && !/\A[[:space:]]*\z/.match?(value)
    end

    def self.contact(value)
      value if text?(value) && !PLACEHOLDER.match?(value)
    end

    def self.validate!(member)
      if member.key?("account_fields")
        raise Invalid, "Guest cannot have private account fields" if member["status"] == "guest"
        AccountFields.validate!(member["account_fields"])
      end
      email = member["email"]
      unless email.nil? || (email.is_a?(String) && email.valid_encoding? && email.bytesize <= 65_535 && !email.include?("\0"))
        raise Invalid, "Invalid private member contact"
      end
      if member.key?("original_name") && !text?(member["original_name"])
        raise Invalid, "Invalid original member name"
      end
      if member.key?("earlier_name") && (!text?(member["earlier_name"]) || member["status"] == "guest")
        raise Invalid, "Invalid private earlier name"
      end
    end

    def self.validate_history!(row)
      data = row.fetch("data")
      unless ENGINES.include?(row["engine"]) && row["table"] == KIND && row["id"] == row["member"] &&
          row["original"] == { "member" => row["id"] } && row["time"] == 0 && !row.key?("expires") &&
          data.size >= 2 && (data.keys - %w[baseline email earlier_name account_fields fields_written]).empty? &&
          data["baseline"].is_a?(String) && /\A[a-f0-9]{64}\z/.match?(data["baseline"]) &&
          data.key?("account_fields") == data.key?("fields_written") &&
          (!data.key?("email") || contact(data["email"])) &&
          (!data.key?("earlier_name") || text?(data["earlier_name"]))
        raise Invalid, "Invalid protected member details"
      end
      if data.key?("account_fields")
        AccountFields.parse(data.fetch("account_fields"))
        written = data["fields_written"]
        return if written == "{}"
        current = AccountFields.parse(written)
        unless current["engine"] == row["engine"] && !current.key?("reading")
          raise Invalid, "Invalid protected member baseline"
        end
      end
    end
  end
end
