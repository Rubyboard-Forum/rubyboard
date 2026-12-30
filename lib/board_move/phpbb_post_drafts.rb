require_relative "phpbb_mail_drafts"
require_relative "post_draft"

module BoardMove
  # Forum drafts use the same escaped editor text as PM drafts. Keep every
  # distinct native draft for a known owner and posting destination.
  class PhpbbPostDrafts < PhpbbMailDrafts
    def read(members:, forums:, topics:, issue:)
      return enum_for(__method__, members: members, forums: forums, topics: topics, issue: issue) unless block_given?
      return unless available?(issue: issue)

      last = 0
      loop do
        rows = @db.query(<<~SQL).rows
          SELECT draft_id,user_id,forum_id,topic_id,save_time,
            CASE WHEN OCTET_LENGTH(draft_subject)<=#{MAX_STORED_SUBJECT} THEN draft_subject ELSE NULL END,
            CASE WHEN OCTET_LENGTH(draft_message)<=#{MAX_STORED_BODY} THEN draft_message ELSE NULL END
          FROM {prefix}drafts WHERE (forum_id<>0 OR topic_id<>0) AND draft_id>#{last}
          ORDER BY draft_id LIMIT 20
        SQL
        break if rows.empty?

        rows.each do |id, member, forum, topic, time, subject, body|
          unless member_id?(member) && members.include?(member) && forums.include?(forum) &&
              (topic == 0 || topics.include?(topic))
            omitted(issue, id, "draft owner or posting destination unavailable")
            next
          end
          row = { "id" => id, "member" => member, "forum" => forum, "topic" => topic, "time" => time,
            "subject" => decode_text(subject), "body" => decode_body(body), "markup" => "bbcode" }
          begin
            PostDraft.validate!(row)
          rescue Invalid
            omitted(issue, id, "invalid or unrepresentable source forum draft omitted")
            next
          end
          yield row
        end
        break if rows.size < 20

        id = rows.last.first
        unless MailDraft.id?(id) && id > last
          omitted(issue, nil, "invalid native forum draft cursor; remaining rows omitted")
          break
        end
        last = id
      end
    end

    def write(row, issue:)
      id = row["id"] if row.is_a?(Hash)
      if row.is_a?(Hash)
        row = row.merge("subject" => utf8_text(row["subject"]), "body" => utf8_text(row["body"]))
      end
      begin
        PostDraft.validate!(row)
      rescue Invalid
        return omitted(issue, id, "invalid forum draft omitted")
      end
      return unless available?(issue: issue, id: id, writing: true)

      member, forum, topic = row.values_at("member", "forum", "topic")
      subject, body = row.values_at("subject", "body")
      if modern? && body.match?(XML_CONTROLS)
        return omitted(issue, id, "forum draft contains unsupported XML characters")
      end
      subject = escaped(subject)
      body = escaped(body)
      body = "<t>#{body}</t>" if modern?
      unless representable?("draft_subject", subject) && representable?("draft_message", body)
        return omitted(issue, id, "forum draft cannot be represented in the native draft columns")
      end

      tables = %w[drafts users forums]
      tables << "topics" if topic.positive?
      begin
        @db.require_transactional!(tables)
      rescue Invalid
        return omitted(issue, id, "forum draft storage is unavailable or nontransactional")
      end
      unless known_destination?(member, forum, topic)
        return omitted(issue, id, "destination forum draft owner or posting destination unavailable")
      end

      if row["markup"] != "bbcode"
        issue.call("draft", id, "phpBB uses the BBCode editor; original draft text retained")
      end
      if %w[question options days].any? { |key| !row[key].to_s.empty? }
        issue.call("draft", id, "phpBB cannot retain forum draft poll fields; original draft text retained")
      end
      @db.insert("drafts", user_id: member, topic_id: topic, forum_id: forum, save_time: row.fetch("time"),
        draft_subject: subject, draft_message: body)
    end

    private

    def available?(issue:, id: nil, writing: false)
      if !@db.table_names.include?("drafts")
        omitted(issue, id, "native forum draft storage unavailable") if writing
        return false
      end
      return true if (COLUMNS - columns("drafts")).empty?
      omitted(issue, id, "incomplete native forum draft schema; draft omitted")
      false
    end

    def known_destination?(member, forum, topic)
      return false unless member_id?(member) && columns("users").include?("user_id") && columns("forums").include?("forum_id")
      restriction = columns("users").include?("user_type") ? " AND user_type<>2" : ""
      return false unless @db.query("SELECT user_id FROM {prefix}users WHERE user_id=#{member}#{restriction} FOR UPDATE").rows == [[member]]

      forum_type = columns("forums").include?("forum_type") ? " AND forum_type=1" : ""
      return false unless @db.query("SELECT forum_id FROM {prefix}forums WHERE forum_id=#{forum}#{forum_type} FOR UPDATE").rows == [[forum]]
      return true if topic.zero?
      return false unless %w[forum_id topic_id].all? { |column| columns("topics").include?(column) }

      @db.query("SELECT topic_id FROM {prefix}topics WHERE topic_id=#{topic} AND forum_id=#{forum} FOR UPDATE").rows == [[topic]]
    end

    def omitted(issue, id, reason)
      issue.call("draft", id, reason)
      nil
    end
  end
end
