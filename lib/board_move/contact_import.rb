module BoardMove
  class ContactImport
    def initialize(authors)
      @authors = authors
      @members = ArchiveIdentity.where(member_id: authors.values).where.not(status: "guest").pluck(:member_id).to_set
      @pairs = Set.new
      @pending = []
    end

    def add(row)
      owner, peer, added = ContactRecord.validate!(row)
      pair = @authors.values_at(owner, peer)
      unless pair.all? { |id| @members.include?(id) } && @pairs.add?(pair)
        raise Invalid, "Repeated, unknown or guest private contact"
      end
      @pending << { member_id: pair.first, peer_id: pair.last, created_at: added && Time.at(added).utc, updated_at: Time.current }
      flush if @pending.size == 250
    end

    def flush
      return if @pending.empty?
      # Keep unknown dates empty. An import does not create an invitation.
      MemberContact.insert_all!(@pending, record_timestamps: false)
      @pending.clear
    end
  end
end
