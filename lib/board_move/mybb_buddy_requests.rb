module BoardMove
  # Pending buddy requests are private historical evidence. MyBB removes
  # them when accepted, declined or cancelled. A read does not create a
  # contact, approve a request or send a notification.
  class MybbBuddyRequests
    UINT = 4_294_967_295
    MEMBER_ID_MAX = 2**63 - 1
    BATCH = 250
    KIND = "inbox_record".freeze
    TABLE = "buddyrequests".freeze
    INTEGER = /\Aint(?:\([0-9]+\))? unsigned\z/
    # The MyBB 1.8.0 upgrade created wider participant columns. The 1.8.6
    # upgrade converted them to int unsigned; recognise both stock layouts.
    PARTICIPANT = /\A(?:big)?int(?:\([0-9]+\))? unsigned\z/

    def self.validate!(fields, engine)
      unless engine == "mybb18" && fields.is_a?(Hash) && fields.keys == ["date"] &&
          fields["date"].is_a?(Integer) && fields["date"].between?(0, UINT)
        raise Invalid, "Invalid MyBB buddy request fields"
      end
      fields
    end

    def initialize(db, engine, issue:)
      raise Invalid, "Unsupported MyBB buddy request profile" unless engine == "mybb18"
      @db, @engine, @issue = db, engine, issue
    end

    def each(members:)
      return enum_for(__method__, members: members) unless block_given?
      return unless @db.table_names.include?(TABLE)
      unless supported_schema?
        report(0, "Unsupported MyBB buddy request schema; requests omitted")
        return
      end

      last = nil
      loop do
        where = last.nil? ? "" : "WHERE id>#{last}"
        rows = @db.query(<<~SQL).rows
          SELECT id,uid,touid,`date` FROM {prefix}buddyrequests #{where} ORDER BY id LIMIT #{BATCH}
        SQL
        rows.each do |id, sender, recipient, date|
          unless id.is_a?(Integer) && id.between?(0, UINT) && (last.nil? || id > last)
            raise Invalid, "Invalid native buddy request cursor"
          end
          last = id
          next report(0, "Invalid native buddy request identifier; omitted") if id.zero?
          unless member_id?(sender) && member_id?(recipient) && sender != recipient &&
              members.include?(sender) && members.include?(recipient)
            report(id, "Buddy request refers to an invalid or excluded participant; omitted")
            next
          end
          fields = { "date" => date }
          begin
            self.class.validate!(fields, @engine)
          rescue Invalid
            report(id, "Invalid native buddy request date; omitted")
            next
          end
          yield({ "member" => sender, "peer" => recipient, "origin_id" => id, "fields" => fields })
        end
        break if rows.size < BATCH
      end
    end

    private

    def member_id?(value)
      value.is_a?(Integer) && value.between?(1, MEMBER_ID_MAX)
    end

    def report(id, reason) = @issue.call(KIND, id, reason)

    def supported_schema?
      columns = @db.query("SHOW FULL COLUMNS FROM {prefix}buddyrequests").rows
      types = { "id" => INTEGER, "uid" => PARTICIPANT, "touid" => PARTICIPANT, "date" => INTEGER }
      columns.map(&:first).sort == types.keys.sort &&
        columns.select { |column| column[4] == "PRI" }.map(&:first) == ["id"] &&
        columns.all? do |name, type, _, nullable, *|
          nullable == "NO" && types.fetch(name).match?(type.downcase)
        end
    end
  end
end
