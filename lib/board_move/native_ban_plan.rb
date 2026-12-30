require "json"
require_relative "access_record"

module BoardMove
  # Reconstruct only sanctions whose source scope is established by the
  # original evidence. Imported account holds are independent of this plan.
  class NativeBanPlan
    SMF_FLAGS = %w[cannot_access cannot_login cannot_post cannot_register].freeze
    FULL = SMF_FLAGS.zip([1, 0, 0, 0]).to_h.freeze
    LEGACY_IP = %w[ip_low1 ip_low2 ip_low3 ip_low4 ip_high1 ip_high2 ip_high3 ip_high4].freeze
    MYBB_DENIES = %w[canview canviewthreads canpostthreads canpostreplys cancp issupermod].freeze
    Entry = Struct.new(:namespace, :chain) do
      def row = chain.first
      def leaf = chain.last
      def data = leaf.fetch("data")
    end
    Restriction = Struct.new(:row, :flags)

    attr_reader :restrictions, :issues

    def initialize(records, engine, now: Time.now.to_i)
      @engine, @now = engine, now
      @issues, @invalid = [], {}
      entries = records.filter_map { |row| unwrap(row) }
      groups = entries.select do |entry|
        (entry.leaf["table"] == "ban_groups" && entry.leaf["type"] == "access_ban") ||
          (entry.leaf["table"] == "usergroups" && entry.leaf["type"] == "access_group")
      end
      @groups = groups.group_by { |e| [e.namespace, e.leaf["table"], e.leaf["id"] || number(e.data["id_ban_group"])] }
      @mybb_members = entries.select { |e| e.leaf["table"] == "users" && e.leaf["type"] == "access_member" }
        .group_by { |e| [e.namespace, e.leaf["member"]] }
      exclusions = entries.select { |e| e.leaf["table"] == "banlist" && possible_exclusion?(e.data) }
      @exclusions = exclusions.group_by(&:namespace).transform_values do |rows|
        rows.map do |other|
          data = other.data
          # nil represents an address exclusion or incomplete selector.
          number(data["ban_userid"]) if data["ban_ip"] == "" && data["ban_email"] == ""
        end.to_h { |member| [member, true] }
      end
      candidates = entries.filter_map do |entry|
        next unless direct_candidate?(entry.row)
        unless active?(entry.row)
          warn(entry.row, "source restriction is outside its active period; account remains disabled")
          next
        end
        flags = scope(entry)
        if flags
          Restriction.new(entry.row, flags)
        else
          warn(entry.row)
          nil
        end
      end
      @restrictions = candidates.group_by { |r| [r.row["member"], engine.start_with?("smf") ? r.flags : FULL] }.values.map do |rows|
        rows.max_by { |r| r.row.fetch("ends", 0).zero? ? Float::INFINITY : r.row["ends"] }
      end
    end

    private

    def direct_candidate?(row)
      row["type"] == "access_ban" && row["active"] == true && row["member"].to_i.positive? &&
        row["forum"].to_i.zero?
    end

    def active?(row)
      direct_candidate?(row) && row.fetch("starts", 0) <= @now &&
        (row.fetch("ends", 0).zero? || row["ends"] > @now)
    end

    def warn(row, reason = "source restriction scope uncertain or unsupported; account remains disabled")
      @issues << { "kind" => "access_ban", "id" => row["member"],
        "reason" => reason }
    end

    def unwrap(row)
      chain, namespace = [row], []
      while chain.last.fetch("table") == "previous_import"
        data = chain.last.fetch("data")
        source, json = data.values_at("source", "record_json")
        raise Invalid, "Invalid restriction evidence" unless source.is_a?(String) && !source.empty?
        namespace << source
        raise Invalid, "Invalid restriction evidence" unless chain.length <= 8 && json.is_a?(String) && json.bytesize <= 1_048_576
        chain << AccessRecord.validate!(JSON.parse(json, max_nesting: 32, allow_duplicate_key: false))
      end
      Entry.new(namespace, chain)
    rescue Invalid, JSON::ParserError, TypeError, NoMethodError
      @invalid[namespace] = true
      warn(row) if direct_candidate?(row)
      nil
    end

    def number(value)
      return value if value.is_a?(Integer)
      value.to_i if value.is_a?(String) && /\A[0-9]{1,10}\z/.match?(value)
    end

    def dates?(entry, starts, ends)
      return false unless starts && ends && [starts, ends].all? { |time| time.between?(0, 2**32 - 1) }
      entry.chain.all? { |row| active?(row) && row.fetch("starts", 0) == starts && row.fetch("ends", 0) == ends }
    end

    def incomplete?(entry)
      (0..entry.namespace.length).any? { |length| @invalid[entry.namespace.take(length)] }
    end

    def scope(entry)
      data = entry.data
      case entry.leaf["table"]
      when "members"
        if data.keys.sort == %w[kind reason] && [nil, "ban", "suspend"].include?(data["kind"]) &&
            (data["reason"].nil? || data["reason"].is_a?(String)) &&
            dates?(entry, entry.leaf.fetch("starts", 0), entry.leaf.fetch("ends", 0))
          FULL
        end
      when "banlist" then phpbb_scope(entry)
      when "ban_items" then smf_scope(entry)
      when "banned" then mybb_scope(entry)
      end
    end

    def possible_exclusion?(data)
      ending = number(data["ban_end"])
      number(data["ban_exclude"]) != 0 && (!ending || ending.zero? || ending >= @now)
    end

    def phpbb_scope(entry)
      data = entry.data
      member = entry.leaf["member"]
      return unless number(data["ban_userid"]) == member && number(data["ban_exclude"]) == 0 &&
        data["ban_ip"] == "" && data["ban_email"] == "" && dates?(entry, number(data["ban_start"]), number(data["ban_end"]))
      return if incomplete?(entry)
      # An active address exclusion could apply to this user. We have no
      # reliable address identity across the migration, so suppress replay.
      exclusions = @exclusions[entry.namespace]
      return if exclusions && (exclusions[nil] || exclusions[member])
      FULL
    end

    def smf_scope(entry)
      data = entry.data
      return unless number(data["id_member"]) == entry.leaf["member"] && data["hostname"] == "" && data["email_address"] == ""
      legacy = LEGACY_IP.all? { |key| number(data[key]) == 0 }
      modern_keys = %w[ip_low ip_high]
      modern = modern_keys.all? { |key| data.key?(key) && data[key].nil? }
      return unless legacy || modern
      return if (LEGACY_IP.any? { |key| data.key?(key) } && !legacy) ||
        (modern_keys.any? { |key| data.key?(key) } && !modern)
      group_id = number(data["id_ban_group"])
      return unless group_id&.positive? && !incomplete?(entry)
      group = @groups.fetch([entry.namespace, "ban_groups", group_id], []).map(&:data).uniq
      return unless group.one?
      group = group.first
      return unless group.key?("expire_time") && (group["expire_time"].nil? || number(group["expire_time"]).to_i > @now)
      ending = group["expire_time"].nil? ? 0 : number(group["expire_time"])
      return unless dates?(entry, number(group["ban_time"]), ending)
      flags = SMF_FLAGS.to_h { |key| [key, number(group[key])] }
      return unless flags.values.all? { |flag| [0, 1].include?(flag) } && flags.values_at(*SMF_FLAGS.first(3)).include?(1)
      return flags if @engine.start_with?("smf")
      FULL if flags["cannot_access"] == 1
    end

    def mybb_scope(entry)
      data = entry.data
      member = entry.leaf["member"]
      gid = number(data["gid"])
      return unless gid&.positive? && number(data["uid"]) == member && dates?(entry, number(data["dateline"]), number(data["lifted"])) && !incomplete?(entry)
      records = @mybb_members.fetch([entry.namespace, member], []).map(&:data).uniq
      return unless records.one? && number(records.first["uid"]) == member && number(records.first["usergroup"]) == gid
      extra = records.first["additionalgroups"]
      return unless extra.is_a?(String) && (extra.empty? || /\A[0-9]+(?:,[0-9]+)*\z/.match?(extra))
      primary = mybb_group(entry, gid)
      return unless primary && number(primary["isbannedgroup"]) == 1 && disabled_mybb_group?(primary)
      return unless extra.split(",").all? { |id| disabled_mybb_group?(mybb_group(entry, number(id))) }
      FULL
    end

    def mybb_group(entry, gid)
      groups = @groups.fetch([entry.namespace, "usergroups", gid], []).select { |e| e.leaf["type"] == "access_group" }.map(&:data).uniq
      groups.first if groups.one? && number(groups.first["gid"]) == gid
    end

    def disabled_mybb_group?(data)
      data && MYBB_DENIES.all? { |flag| number(data[flag]) == 0 }
    end
  end
end
