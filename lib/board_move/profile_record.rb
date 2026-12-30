require "digest"
require "set"
require_relative "native_profile_recovery"
require_relative "builtin_profile"

module BoardMove
  # The definition digest binds each value to the native field's original
  # meaning and privacy settings. A matching name alone is insufficient.
  module ProfileRecord
    KEYS = %w[engine field member label value personal fingerprint].freeze

    def self.validate!(row, source_engine: "rubyboard")
      engine, key, member, label, value, personal, fingerprint = row.values_at(*KEYS)
      unless ENGINES.include?(engine) && (source_engine == "rubyboard" || source_engine == engine) &&
          (BuiltinProfile.builtin?(key) ? BuiltinProfile.valid_record?(row) : key.is_a?(String) && /\A[a-zA-Z0-9_]{1,128}\z/.match?(key)) &&
          member.is_a?(Integer) && member.between?(1, 2**63 - 1) &&
          valid_text?(label) && label.length <= 255 && valid_text?(value) && value.bytesize <= 256 * 1024 &&
          [true, false].include?(personal) && fingerprint.is_a?(String) && /\A[0-9a-f]{64}\z/.match?(fingerprint)
        raise Invalid, "Invalid profile field record"
      end
      row.slice(*KEYS)
    end

    def self.valid_text?(text)
      text.is_a?(String) && !text.empty? && text.valid_encoding? && !text.include?("\0")
    end

    def self.adapter(db, engine)
      case engine
      when "smf20", "smf21"
        require_relative "smf_profile"
        SmfProfile.new(db, engine)
      when "mybb18"
        require_relative "mybb_profile"
        MybbProfile.new(db, engine)
      when "phpbb30", "phpbb31", "phpbb32", "phpbb33"
        require_relative "phpbb_profile"
        PhpbbProfile.new(db, engine)
      else
        raise Invalid, "Unknown profile field engine"
      end
    end

    def self.read(db, engine, package, members:, issue:, saved: [])
      adapter(db, engine).read(members: members, issue: issue) do |row|
        begin
          fields = validate!(row.merge("engine" => engine))
          raise Invalid unless members.include?(fields["member"])
          raise Invalid if JSON.generate(fields).bytesize + 32 > Package::MAX_LINE
        rescue Invalid
          issue.call("profile", row["member"], "invalid or oversized field value omitted")
          next
        end
        package.add("profile", **fields)
      end
      BuiltinProfile.new(db, engine).read(members: members, issue: issue) do |row|
        begin
          fields = validate!(row, source_engine: engine)
          raise Invalid unless members.include?(fields["member"]) && JSON.generate(fields).bytesize + 32 <= Package::MAX_LINE
        rescue Invalid
          issue.call("profile", row["member"], "Invalid or oversized stock profile value omitted")
          next
        end
        package.add("profile_archive", **fields)
      end
      NativeProfileRecovery.new(db, engine, issue: issue).export(package, saved: saved, members: members)
    end

    class Writer
      def initialize(db, engine, issue:, restore: ENV.fetch("RESTORE_PROFILE_FIELDS", "no"))
        raise Invalid, "Use RESTORE_PROFILE_FIELDS=yes or no" unless %w[yes no].include?(restore)
        @db, @engine, @issue = db, engine, issue
        @restore = restore == "yes"
        @attempted = Set.new
        @written = Digest::SHA256.new
        @archived = Digest::SHA256.new
        @recovery = NativeProfileRecovery.new(@db, @engine, issue: @issue)
      end

      def apply(row, accounts, history: nil)
        fields = ProfileRecord.validate!(row)
        id = fields.fetch("member")
        raise Invalid, "Guest profile field" if accounts.guest?("author" => id)
        new_id = accounts.ids.fetch(id) { raise Invalid, "Unknown profile account" }
        key = fields.fetch("field")
        raise Invalid, "Repeated profile field" unless @attempted.add?(NativeProfileRecovery.key(fields))
        if BuiltinProfile.builtin?(key)
          @issue.call("profile", id, "Stock profile value kept private; native display requires separate review")
        elsif !@restore
          @issue.call("profile", id, "field #{key} held, native restoration disabled")
        else
          if NativeProfileRecovery.family(fields["engine"]) == NativeProfileRecovery.family(@engine)
            @adapter ||= ProfileRecord.adapter(@db, @engine)
            if @adapter.write(fields, member: new_id, issue: @issue)
              @written.update(JSON.generate([id, key, fields["fingerprint"]]))
              return
            end
          else
            @issue.call("profile", id, "field #{key} belongs to another forum engine")
          end
        end
        archived = @recovery.store(history, fields, member: new_id) if history
        @archived.update(JSON.generate([id, fields.fetch("engine"), key, fields.fetch("fingerprint"), archived]))
      end

      # A field enabled or withdrawn between rehearsal and approval changes
      # the result. Native auto-increment IDs can advance during rehearsal.
      def approval_input = [@restore, @written.hexdigest, @archived.hexdigest]
    end
  end
end
