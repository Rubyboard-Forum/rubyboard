module BoardMove
  module DiscussionLink
    TARGETS = { "topic_alias" => "topic", "forum_alias" => "forum", "post_alias" => "post", "board_pin" => "topic" }.freeze
    KINDS = TARGETS.keys.freeze
    SOURCE = /\A[a-z0-9][a-z0-9_-]{0,39}\z/

    def self.validate!(row)
      type = row.fetch("type")
      target = TARGETS.fetch(type)
      valid = HistoryRecord.id?(row[target])
      if type == "board_pin"
        valid &&= row.keys.sort == %w[topic type]
      else
        valid &&= HistoryRecord.id?(row["old_id"]) && (row.keys - ["type", target, "old_id", "source"]).empty?
        if row.key?("source")
          valid &&= row["source"].is_a?(String) && SOURCE.match?(row["source"])
        else
          valid &&= type == "topic_alias" && row["old_id"] != row["topic"]
        end
      end
      raise Invalid, "Invalid discussion link" unless valid
      target
    end
  end
end
