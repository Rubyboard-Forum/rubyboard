require "digest"
require "json"

module BoardMove
  # Native IDs can be reused after a deletion. Bind private fallback data
  # to the account that occupied each ID at write time.
  class NativeMemberFingerprints
    def initialize(db, engine)
      @db, @engine = db, engine
    end

    def fetch(ids)
      table, columns, key = case @engine
      when "mybb18" then %w[users uid,regdate,username uid]
      when "smf20", "smf21" then %w[members id_member,date_registered,member_name id_member]
      else %w[users user_id,user_regdate,username user_id]
      end
      result = {}
      ids.each_slice(250) do |page|
        list = page.map { |id| Integer(id) }.join(",")
        @db.query("SELECT #{columns} FROM {prefix}#{table} WHERE #{key} IN (#{list})").rows.each do |id, stamp, name|
          result[id] = Digest::SHA256.hexdigest(JSON.generate([@engine, id, stamp, name]))
        end
      end
      result
    end
  end
end
