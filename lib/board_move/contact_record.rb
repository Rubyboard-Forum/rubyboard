module BoardMove
  # Each row represents one person's own address book. The other person
  # need not have added them. Older PHP boards have no "added on" date.
  module ContactRecord
    def self.validate!(row)
      unless row.is_a?(Hash) && row.keys.sort == %w[added member peer type] && row["type"] == "contact" &&
          [row["member"], row["peer"]].all? { |id| id.is_a?(Integer) && id.between?(1, 2**63 - 1) } &&
          row["member"] != row["peer"] && (row["added"].nil? || (row["added"].is_a?(Integer) && row["added"].between?(1, 4_294_967_295)))
        raise Invalid, "Invalid private contact"
      end
      row.values_at("member", "peer", "added")
    end

    def self.export(package)
      MemberContact.find_each do |contact|
        package.add("contact", member: contact.member_id, peer: contact.peer_id, added: contact.created_at&.to_i)
      end
    end
  end
end
