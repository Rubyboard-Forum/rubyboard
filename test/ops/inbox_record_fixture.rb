module InboxRecordFixture
  PEOPLE = { 1 => "Author", 2 => "Host", 6 => "Reader" }.freeze

  def self.rows
    BoardMove::ENGINES.map.with_index do |engine, index|
      entry = { "type" => "inbox_record", "engine" => engine, "catalog" => "d#{index}" * 16,
        "kind" => "rule", "member" => index.even? ? 1 : 2, "origin_id" => 89 }
      entry["fields"] = case engine
      when "mybb18"
        entry.merge!("peer" => 6, "kind" => "buddy_request")
        { "date" => 4_294_967_295 }
      when "smf20", "smf21"
        { "rule_name" => "Volunteers 💌", "is_or" => 0, "delete_pm" => 1,
          "criteria" => engine == "smf20" ? "a:1:{i:0;s:3:\"a\0b\";}" : '[{"t":"sub","v":"gallery"}]',
          "actions" => engine == "smf20" ? "a:0:{}" : "[]" }
      else
        { "rule_check" => 1, "rule_connection" => 1, "rule_string" => "Route &amp; ☕\n",
          "rule_user_id" => 0, "rule_group_id" => 0, "rule_action" => index + 1,
          "rule_folder_id" => -2, "user_message_rules" => index % 2 }
      end
      entry
    end
  end

  def self.check!(actual, members)
    raise "Private inbox record changed" unless normalize(actual, members) == normalize(rows, PEOPLE)
    actual.size
  end

  def self.normalize(entries, members)
    entries.sort_by { |row| row.fetch("catalog") }.map do |entry|
      row = entry.merge("member" => members.fetch(entry.fetch("member")))
      row["peer"] = members.fetch(entry["peer"]) if entry.key?("peer")
      row
    end
  end
  private_class_method :normalize
end
