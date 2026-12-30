module BoardMove
  # The identifiers below are evidence from the original board only. No
  # participant, reviewer or inbox is selected by a destination account ID.
  module MessageCases
    REPORT = "private_message_report"
    FLAG = "private_message_flag"
    KINDS = [REPORT, FLAG].freeze
    RETENTION = 90 * 86_400
    PHPBB = %w[phpbb30 phpbb31 phpbb32 phpbb33].freeze
    FLAGS = %w[user_notify report_closed reported_post_enable_bbcode reported_post_enable_smilies
      reported_post_enable_magic_url message_reported].freeze
    TEXT = %w[report_text reported_post_text reported_post_uid reported_post_bitfield reason_title reason_description].freeze
    REPORT_IDS = %w[report_id reason_id post_id pm_id user_id report_time author_id message_time].freeze
    LOCAL_FIELDS = %w[author_id reporter_id reviewer_id category outcome body private_message_id imported_recipient_id
      sent_at created_at updated_at resolved_at excluded_reviewers].freeze

    def self.validate!(row)
      data = row.fetch("data")
      fail_record unless row["original"].empty?
      if row["engine"] == "rubyboard"
        validate_local(row, data)
      elsif PHPBB.include?(row["engine"]) && !row.key?("expires")
        validate_phpbb(row, data)
      else
        fail_record
      end
    end

    def self.validate_phpbb(row, data)
      if row["kind"] == FLAG
        fail_record unless row["table"] == "privmsgs" && data["msg_id"] == row["id"] &&
          data["message_reported"] == 1 && row["time"] == data.fetch("message_time", 0) &&
          (data.keys - %w[msg_id author_id message_time message_reported]).empty?
        integers = %w[msg_id author_id message_time]
      else
        fail_record unless row["table"] == "reports" && data["report_id"] == row["id"] &&
          row["time"] == data["report_time"] && data["post_id"] == 0 && HistoryRecord.id?(data["pm_id"]) &&
          data.key?("report_closed") && (data.keys - FLAGS - TEXT - REPORT_IDS).empty?
        integers = REPORT_IDS
      end
      data.slice(*integers).each_value { |value| fail_record unless HistoryRecord.timestamp?(value) }
      data.slice(*FLAGS).each_value { |value| fail_record unless [0, 1].include?(value) }
      data.slice(*TEXT).each_value { |value| fail_record unless value.nil? || value.is_a?(String) }
    end

    def self.validate_local(row, data)
      fail_record unless row["kind"] == REPORT && row["table"] == "message_reports" &&
        data.keys.sort == LOCAL_FIELDS.sort && row["expires"] == row["time"] + RETENTION &&
        data["created_at"] == row["time"] && %w[created_at updated_at sent_at].all? { |key| HistoryRecord.timestamp?(data[key]) } &&
        data["body"].is_a?(String) && %w[spam harassment unsafe privacy other].include?(data["category"])
      author, reporter, reviewer = data.values_at("author_id", "reporter_id", "reviewer_id")
      fail_record unless HistoryRecord.id?(author) && HistoryRecord.id?(reporter) && author != reporter
      copies = data.values_at("private_message_id", "imported_recipient_id").compact
      fail_record unless copies.one? && HistoryRecord.id?(copies.first)
      excluded = data["excluded_reviewers"]
      fail_record unless excluded.is_a?(String) && excluded.bytesize <= 200_000
      conflicts = JSON.parse(excluded)
      fail_record unless conflicts.is_a?(Array) && conflicts.all? { |id| HistoryRecord.id?(id) } &&
        conflicts == conflicts.uniq.sort && (conflicts & [author, reporter]).empty?
      if data["resolved_at"].nil?
        fail_record unless data["outcome"].nil? && reviewer.nil?
      else
        fail_record unless HistoryRecord.timestamp?(data["resolved_at"]) && %w[handled dismissed].include?(data["outcome"]) &&
          HistoryRecord.id?(reviewer) && ![author, reporter, *conflicts].include?(reviewer)
      end
    rescue JSON::ParserError
      fail_record
    end

    def self.fail_record
      raise Invalid, "Invalid private message case"
    end
    private_class_method :fail_record, :validate_local, :validate_phpbb

    def self.export(package)
      return unless BoardMove.preserve_message_reports?
      package.history_key
      cutoff = Time.at(package.history_cutoff).utc - MessageReport::RETENTION
      MessageReport.where("created_at > ?", cutoff).find_in_batches(batch_size: 25) do |batch|
        excluded = MessageReportConflict.where(message_report_id: batch.map(&:id)).order(:member_id)
          .pluck(:message_report_id, :member_id).group_by(&:first)
        batch.each do |report|
          data = report.slice(*(LOCAL_FIELDS - ["excluded_reviewers"])).transform_values do |value|
            value.respond_to?(:utc) ? value.utc.to_i : value
          end
          data["excluded_reviewers"] = JSON.generate(excluded.fetch(report.id, []).map(&:last))
          package.add_history({ "kind" => REPORT, "table" => "message_reports", "id" => report.id,
            "time" => report.created_at.to_i, "expires" => report.expires_at.to_i, "data" => data })
        end
      end
    end
  end
end
