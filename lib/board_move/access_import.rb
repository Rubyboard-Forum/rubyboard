require_relative "access_record"

module BoardMove
  class AccessImport
    def initialize(source)
      @source = source
      @records, @groups = [], {}
      @memberships = AccessRecord::Memberships.new
    end

    def add(row)
      @records << AccessRecord.validate!(row)
      @memberships.add(row)
    end

    def apply!(authors:, forums:)
      StaffReview.new(@records).member_ids.each_slice(500) do |ids|
        local_ids = authors.values_at(*ids).compact
        ArchiveIdentity.where(member_id: local_ids, status: "active").update_all(status: "restricted")
      end
      @records.select { |row| row["type"] == "access_group" }.each { |row| add_group(row) }
      @records.each_with_index do |row, index|
        member_id = authors[row["member"]]
        member_id = nil unless member_id && ArchiveIdentity.exists?(member_id: member_id)
        group_id = @groups[row["type"] == "access_group" ? row["id"] : row["group"]]
        if row["type"] == "access_member" && row["active"] && group_id && member_id && @memberships.include?(row)
          # Deliberately keep historical membership on the disabled imported
          # account, in a newly created group which has no forum grants.
          Membership.insert_all([{ group_id: group_id, member_id: member_id, created_at: Time.current, updated_at: Time.current }],
            unique_by: %i[member_id group_id])
        end
        if member_id && AccessRecord.active_direct_ban?(row)
          ArchiveIdentity.where(member_id: member_id).where.not(status: "guest").update_all(status: "restricted")
        end
        ImportedAccessRecord.create!(source: @source, kind: row.fetch("type"), position: index,
          local_group_id: group_id, local_member_id: member_id, local_forum_id: forums[row["forum"]], payload: JSON.generate(row))
      end
    end

    private

    def add_group(row)
      id = row.fetch("id")
      raise Invalid, "Repeated imported group #{id}" if @groups.key?(id)
      base = AccessRecord.safe_group_name(row, 40)
      name = base
      n = 1
      while Group.exists?(["LOWER(name)=?", name.downcase])
        n += 1
        name = "#{base} (#{n})"
      end
      group = Group.create!(name: name)
      @groups[id] = group.id
      ImportReference.create!(source: @source, kind: "group", original_id: id, local_id: group.id, original_name: row.fetch("name"))
    end
  end
end
