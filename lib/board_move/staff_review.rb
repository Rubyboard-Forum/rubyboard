require "set"

module BoardMove
  # Catch known staff assignments before a claim code can be issued.
  # These are conservative holds, not an implementation of another
  # forum's effective-permissions calculation. Plugins still need review.
  class StaffReview
    def initialize(records)
      @records = records
      @members, @groups = Set.new, Set.new
      @roles, @options = Set.new, Set.new
    end

    def member_ids
      # phpBB describes roles and individual permissions separately from
      # assignments. The package can store them in any order.
      @records.each do |row|
        data = row.fetch("data")
        case row["table"]
        when "acl_roles"
          @roles << data["role_id"].to_i if %w[a_ m_].include?(data["role_type"])
        when "acl_options"
          @options << data["auth_option_id"].to_i if data["auth_option"].to_s.start_with?("a_", "m_")
        end
      end
      @records.each { |row| assignment(row) }
      @records.each do |row|
        next unless review_membership?(row) && @groups.include?(row["group"])
        @members << row["member"]
      end
      @members.select(&:positive?)
    end

    private

    def review_membership?(row)
      return false unless row["type"] == "access_member"
      return true if row["active"] == true

      # SMF calculates post-count group permissions from id_post_group.
      # The move records this as an inactive membership because it is not
      # a manually assigned group. Its verified staff privileges still need
      # review before an identity can be claimed.
      data = row.fetch("data")
      row["table"] == "members" && row["active"] == false && row["group"].to_i.positive? &&
        data["id_member"] == row["member"] && data["id_post_group"] == row["group"]
    end

    def assignment(row)
      data = row.fetch("data")
      case row["table"]
      when "acl_groups", "acl_users"
        role, option = data["auth_role_id"].to_i, data["auth_option_id"].to_i
        if (role.positive? && @roles.include?(role)) || (option.positive? && @options.include?(option) && data["auth_setting"].to_i == 1)
          row["table"] == "acl_users" ? @members << row["member"].to_i : @groups << row["group"].to_i
        end
      when "moderators"
        if data.key?("isgroup") # MyBB stores either a user or a group in id.
          data["isgroup"].to_i == 1 ? @groups << data["id"].to_i : @members << data["id"].to_i
        else
          @members << data["id_member"].to_i
        end
      when "moderator_groups"
        @groups << data["id_group"].to_i
      when "members"
        @members << row["member"] if review_membership?(row) && [1, 2].include?(row["group"])
      when "permissions", "board_permissions"
        if data["add_deny"].to_i == 1 && %w[admin_forum moderate_forum moderate_board].include?(data["permission"])
          @groups << data["id_group"].to_i
        end
      when "usergroups"
        @groups << row["id"] if %w[cancp canmodcp issupermod].any? { |flag| data[flag].to_i == 1 }
      when "forum_grants"
        @groups << row["group"] if data["can_moderate"] == true
      end
    end
  end
end
