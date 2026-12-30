require "securerandom"
require "set"
require_relative "native_signature"
require_relative "member_visibility"

module BoardMove
  class NativeAccounts
    attr_reader :ids, :aliases, :issues

    def initialize(db, engine, digest)
      @db, @engine, @tag = db, engine, digest[0, 12]
      @ids, @aliases, @posts, @threads = {}, {}, Hash.new(0), Hash.new(0)
      @guests = Set.new
      @issues = []
      @signature = NativeSignature.new(db, engine)
    end

    def register_guest(id)
      check_new_id!(id)
      @guests << id
    end

    def add(row)
      id = row.fetch("id")
      check_new_id!(id)
      original = row.fetch("name")
      raise Invalid, "Invalid handle" unless /\A[a-zA-Z0-9][a-zA-Z0-9_.-]{1,23}\z/.match?(original)
      email = placeholder(id)
      table, name, contact = if phpbb?
        %w[users username_clean user_email]
      elsif smf?
        %w[members member_name email_address]
      else
        %w[users username email]
      end
      raise Invalid, "Board already moved" if taken?(table, contact, email)
      handle = original
      if taken?(table, name, handle)
        handle = "rb#{@tag[0, 6]}_#{id}"
        raise Invalid, "Account alias in use" if taken?(table, name, handle)
        @aliases[id] = handle
      end
      stamp = Integer(row.fetch("time"))
      @guests << id if row["status"] == "guest"
      signature, reason = if @guests.include?(id) && row["signature"] && row["signature"] != ""
        ["", "anonymous author has no native profile signature; omitted"]
      else
        @signature.encode(row["signature"])
      end
      @issues << { "kind" => "signature", "id" => id, "reason" => reason } if reason
      # No source address, credential, privilege or session can activate a
      # destination account. Restore access separately after checking ownership.
      @ids[id] = if phpbb?
        legacy = @engine == "phpbb30" ? { user_occ: "", user_interests: "" } : {}
        @db.insert("users", username: handle, username_clean: handle.downcase, user_regdate: stamp,
          group_id: 0, user_type: 1, user_inactive_reason: 3, user_inactive_time: Time.now.to_i, user_email: email,
          user_password: "", user_permissions: "", user_sig: signature, user_allow_massemail: 0, user_notify_pm: 0, **presence_defaults, **legacy)
      elsif smf?
        legacy = @engine == "smf20" ? { message_labels: "", openid_uri: "" } : {}
        @db.insert("members", member_name: handle, real_name: handle, email_address: email,
          date_registered: stamp, is_activated: 10, passwd: SecureRandom.hex(20),
          id_group: 0, id_post_group: 0, additional_groups: "",
          buddy_list: "", signature: signature, ignore_boards: "", **presence_defaults, **legacy)
      else
        @db.insert("users", username: handle, email: email, regdate: stamp, usergroup: 7, additionalgroups: "", displaygroup: 0,
          password: SecureRandom.hex(16), loginkey: SecureRandom.hex(24), allownotices: 0,
          signature: signature, buddylist: "", ignorelist: "", pmfolders: '0**$%%$1**$%%$2**$%%$3**$%%$4**', notepad: "", usernotes: "", **presence_defaults)
      end
      yield @ids[id], signature, reason if block_given?
      @ids[id]
    end

    def placeholder(id) = "rb-#{@tag}-#{id}@example.invalid"

    def author(row)
      return phpbb? ? 1 : 0 if guest?(row)
      @ids.fetch(row["author"])
    end

    def guest?(row)
      row.fetch("author").zero? || @guests.include?(row["author"])
    end

    def published(row, first:, counted: true)
      return if guest?(row)
      id = author(row)
      @posts[id] += counted ? 1 : 0
      @threads[id] += 1 if first
    end

    def recount
      @posts.each do |uid, count|
        if phpbb?
          @db.update("users", "user_id", uid, user_posts: count)
        elsif smf?
          @db.update("members", "id_member", uid, posts: count)
        else
          @db.update("users", "uid", uid, postnum: count, threadnum: @threads[uid])
        end
      end
    end

    private

    # Presence and email stay private even if the owner later reactivates
    # the account. Reduced schemas may lack one or both switches.
    def presence_defaults
      @presence_defaults ||= begin
        table = smf? ? "members" : "users"
        columns = @db.query(<<~SQL).rows.flatten
          SELECT column_name FROM information_schema.columns WHERE TABLE_SCHEMA=DATABASE()
          AND TABLE_NAME='{prefix}#{table}'
        SQL
        MemberVisibility.private_defaults(@engine).slice(*columns).transform_keys(&:to_sym)
      end
    end

    def check_new_id!(id)
      return if id.is_a?(Integer) && id.positive? && !@ids.key?(id) && !@guests.include?(id)
      raise Invalid, "Invalid or repeated member"
    end

    def smf? = @engine.start_with?("smf")
    def phpbb? = @engine.start_with?("phpbb")

    def taken?(table, field, value)
      @db.query("SELECT 1 FROM {prefix}#{table} WHERE LOWER(#{field})=CONVERT(X'#{value.downcase.unpack1('H*')}' USING utf8mb4) LIMIT 1 FOR UPDATE").rows.any?
    end
  end
end
