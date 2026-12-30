module BoardMove
  # The member/post relationship is authoritative. A native aggregate
  # cannot establish who thanked whom, or when they did it.
  class PostLikes
    KIND = "post_like".freeze
    attr_reader :records

    def initialize
      @members = Set.new
      @records = {}
    end

    def register(row)
      @members.add(row.fetch("id")) unless row["status"] == "guest"
    end

    def add(row)
      pair = row.values_at("post", "member")
      unless row.keys.sort == %w[member post time type] && row["type"] == KIND &&
          pair.all? { |id| HistoryRecord.id?(id) } && valid_time?(row["time"])
        raise Invalid, "Invalid post thanks"
      end
      raise Invalid, "Repeated thanks for one post" if records.key?(pair)
      records[pair.freeze] = row.freeze
    end

    def verify!(reader, digest)
      unless records.empty?
        owners = {}
        records.each_key do |post, member|
          raise Invalid, "Thanks require a retained member account" unless @members.include?(member)
          owners[post] = nil
        end
        reader.each do |row|
          next unless row["type"] == "post" && owners.key?(row["id"])
          raise Invalid, "Ambiguous post for thanks" if owners[row["id"]]
          owners[row["id"]] = row.fetch("author")
        end
        raise Invalid, "Discussions changed while checking thanks" unless reader.digest == digest
        records.each_key do |post, member|
          raise Invalid, "Missing post for thanks" if owners[post].nil?
          raise Invalid, "Members cannot thank themselves" if owners[post] == member
        end
      end
      @members = nil
      records.freeze
    end

    private

    def valid_time?(time) = time.is_a?(Integer) && time.between?(0, [Time.now.to_i, 2**32 - 1].min)
  end
end
