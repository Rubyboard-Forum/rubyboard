require "securerandom"
require "json"
require_relative "discussion_link"
require_relative "access_snapshot"
require_relative "report_reopening"
require_relative "message_cases"
require_relative "case_review"
require_relative "community_history"
require_relative "native_topic_ratings"
require_relative "staff_history"
require_relative "watch_history"
require_relative "alert_history"
require_relative "hidden_smf_poll"
require_relative "native_poll_fallback"
require_relative "smf_history_details"
require_relative "smf_cases"
require_relative "signature_record"
require_relative "member_evidence"
require_relative "member_notes"
require_relative "member_visibility"
require_relative "mail_folder_record"
require_relative "group_mail_record"
require_relative "native_undeliverable_mail"
require_relative "protected_mail_file"
require_relative "native_file_details"
require_relative "protected_image"
require_relative "protected_post_file"
require_relative "hidden_file"
require_relative "protected_draft"
require_relative "protected_forum_rule"
require_relative "protected_help"
require_relative "protected_calendar"
require_relative "protected_activity"
require_relative "protected_smiley"
require_relative "protected_reason"
require_relative "protected_notice"
require_relative "protected_inbox"
require_relative "native_poll_metadata"
require_relative "native_mail_draft_deadline"
require_relative "native_mail_deadline"
require_relative "native_mail_threads"
require_relative "native_mail_details"
require_relative "native_mail_filing"
require_relative "native_mail_delivery"
require_relative "native_mail_receipts"
require_relative "native_mail_read_time"
require_relative "native_post_formats"
require_relative "post_control_transfer"
require_relative "post_like_transfer"

module BoardMove
  # Original identifiers belong to one board. Only the top-level links
  # are translated, and a missing link must never match by name or number.
  module HistoryRecord
    CATALOGS = [ProtectedHelp, ProtectedCalendar, ProtectedActivity, ProtectedReason, ProtectedNotice, ProtectedSmiley].to_h { |codec| [codec.kind, codec] }.freeze
    NATIVE_ONLY = (CATALOGS.keys + [NativeFileDetails::KIND, MemberVisibility::BINDING, MemberNotes::BINDING, AlertHistory::OWNER, SmfHistoryDetails::BINDING, SmfCases::BINDING, NativeTopicRatings::BINDING, SignatureRecord::KIND,
      MemberEvidence::KIND] + %w[forum_rule_original rank_original artwork_original smf_icon_pair
      photo_location quote_location post_format post_control post_like member_display member_contact site_settings discussion_link
      poll_guest_count poll_fallback poll_fallback_choice poll_fallback_ballot mail_draft_deadline mail_deadline mail_filing mail_delivery mail_read_time mail_receipt inbox_original profile_archive private_preference mail_folder
      mail_thread group_mail undeliverable_mail mail_subject mail_details mail_file_head mail_file_part
      image_original_head image_original_part post_file_head post_file_part] + ProtectedDraft::HEADS + ProtectedDraft::PARTS).freeze
    KINDS = (%w[moderation warning report report_note revision edit appeal decision review removed pending evidence] +
      [MemberVisibility::KIND, HiddenFile::HEAD, HiddenFile::PART, AccessSnapshot::KIND, WatchHistory::KIND, ReportReopening::TOMBSTONE] + MessageCases::KINDS +
      MemberNotes::KINDS + CommunityHistory::KINDS + AlertHistory::KINDS + StaffHistory::KINDS + SmfHistoryDetails::KINDS + SmfCases::KINDS + HiddenSmfPoll::KINDS).freeze
    ALL_KINDS = (KINDS + NATIVE_ONLY).freeze
    LINKS = %w[actor member forum topic post].freeze
    KEYS = %w[origin engine table kind id time data original expires] + LINKS

    def self.build(row, engine:, origin:)
      validate!(row.merge("engine" => engine, "origin" => origin, "original" => row.slice(*LINKS)))
    end

    def self.validate!(row)
      raise Invalid, "Invalid history structure" unless row.is_a?(Hash) && (row.keys - KEYS).empty?
      unless ALL_KINDS.include?(row["kind"]) && (ENGINES + ["rubyboard"]).include?(row["engine"]) &&
          row["origin"].is_a?(String) && /\A[a-f0-9]{32}\z/.match?(row["origin"]) &&
          field?(row["table"]) && id?(row["id"]) && timestamp?(row["time"]) &&
          (!row.key?("expires") || (timestamp?(row["expires"]) && row["expires"] > row["time"]))
        raise Invalid, "Invalid history identifier or date"
      end
      refs = row["original"]
      unless refs.is_a?(Hash) && (refs.keys - LINKS).empty? && refs.values.all? { |value| id?(value) } &&
          row.slice(*LINKS).all? { |key, value| refs.key?(key) && id?(value) }
        raise Invalid, "Invalid history reference"
      end
      data = row["data"]
      unless data.is_a?(Hash) && data.size.between?(1, 150) &&
          data.all? { |key, value| field?(key) && scalar?(value) }
        raise Invalid, "Invalid historical fields"
      end
      if row["engine"] == "rubyboard" && row["kind"] == "revision"
        unless row["table"] == "post_revisions" && row["time"].positive? &&
            data["body"].is_a?(String) && %w[plain markdown bbcode].include?(data["markup"])
          raise Invalid, "Invalid archived revision"
        end
      end
      if %w[profile_archive private_preference mail_folder].include?(row["kind"])
        with_baseline = row["kind"] != "private_preference"
        keys = with_baseline ? %w[baseline original owner] : %w[author original owner target]
        fingerprints = case row["kind"]
        when "mail_folder" then [data["baseline"]]
        when "profile_archive" then [data["baseline"]].compact # No native field on this platform.
        else data.values_at("author", "target").compact
        end
        unless ENGINES.include?(row["engine"]) && row["table"] == row["kind"] &&
            refs.keys == ["member"] && row["member"] == refs["member"] && data.keys.sort == keys &&
            data["original"].is_a?(String) && data["original"].bytesize.between?(2, row["kind"] == "profile_archive" ? 640 * 1024 : 32_768) &&
            (fingerprints + [data["owner"]]).all? { |s| s.is_a?(String) && /\A[a-f0-9]{64}\z/.match?(s) }
          raise Invalid, "Invalid native member archive"
        end
        begin
          original = JSON.parse(data["original"], allow_duplicate_key: false)
          MailFolderRecord.validate!(original) if row["kind"] == "mail_folder"
          unless original.is_a?(Hash) && original["member"].is_a?(Integer) && original["member"] == row["member"]
            raise Invalid, "Mismatched native archive owner"
          end
        rescue JSON::ParserError
          raise Invalid, "Unreadable native member archive"
        end
      end
      if [ProtectedMailFile::HEAD, ProtectedMailFile::PART].include?(row["kind"])
        ProtectedMailFile.validate!(row)
      end
      NativeFileDetails.validate!(row) if row["kind"] == NativeFileDetails::KIND
      if [ProtectedPostFile::HEAD, ProtectedPostFile::PART].include?(row["kind"])
        ProtectedPostFile.validate!(row)
      end
      if [ProtectedImage::HEAD, ProtectedImage::PART].include?(row["kind"])
        ProtectedImage.validate!(row)
      end
      if [HiddenFile::HEAD, HiddenFile::PART].include?(row["kind"])
        HiddenFile.validate!(row)
      end
      HiddenSmfPoll.validate!(row) if HiddenSmfPoll::KINDS.include?(row["kind"])
      NativePollFallback.validate!(row) if NativePollFallback::KINDS.include?(row["kind"])
      MemberVisibility.validate!(row) if [MemberVisibility::KIND, MemberVisibility::BINDING].include?(row["kind"])
      MemberNotes.validate!(row) if MemberNotes::KINDS.include?(row["kind"]) || row["kind"] == MemberNotes::BINDING
      AlertHistory.validate!(row) if AlertHistory::KINDS.include?(row["kind"])
      AlertHistory::Owners.validate!(row) if row["kind"] == AlertHistory::OWNER
      MessageCases.validate!(row) if MessageCases::KINDS.include?(row["kind"])
      ReportReopening.validate!(row)
      WatchHistory.validate!(row) if row["kind"] == WatchHistory::KIND
      SmfCases.validate!(row) if SmfCases::KINDS.include?(row["kind"])
      SmfCases.validate_binding!(row) if row["kind"] == SmfCases::BINDING
      SmfHistoryDetails.validate!(row) if SmfHistoryDetails::KINDS.include?(row["kind"])
      SmfHistoryDetails.validate_binding!(row) if row["kind"] == SmfHistoryDetails::BINDING
      NativeTopicRatings.validate_binding!(row) if row["kind"] == NativeTopicRatings::BINDING
      CommunityHistory.validate!(row) if CommunityHistory::KINDS.include?(row["kind"])
      StaffHistory.validate!(row) if StaffHistory::KINDS.include?(row["kind"])
      AccessSnapshot.validate!(row) if row["kind"] == AccessSnapshot::KIND
      ProtectedDraft.validate!(row) if ProtectedDraft::KINDS.include?(row["kind"])
      group_mail!(row) if row["kind"] == "group_mail"
      NativeUndeliverableMail.unpack(row) if row["kind"] == NativeUndeliverableMail::KIND
      ProtectedInbox.unpack(row) if row["kind"] == "inbox_original"
      mail_subject_binding(row) if row["kind"] == "mail_subject"
      NativeMailThreads.validate!(row) if row["kind"] == NativeMailThreads::KIND
      NativeMailDetails.unpack(row) if row["kind"] == NativeMailDetails::KIND
      NativeMailDeadline.binding!(row) if row["kind"] == NativeMailDeadline::KIND
      PostLikeTransfer.validate!(row) if row["kind"] == PostLikes::KIND
      PostControlTransfer.validate!(row) if row["kind"] == PostControls::KIND
      NativePostFormats.validate!(row) if row["kind"] == NativePostFormats::KIND
      NativeMailFiling.unpack(row) if row["kind"] == NativeMailFiling::KIND
      NativeMailReadTime.unpack(row) if row["kind"] == NativeMailReadTime::KIND
      NativeMailDelivery.unpack(row) if row["kind"] == NativeMailDelivery::KIND
      NativeMailReceipts.unpack(row) if row["kind"] == NativeMailReceipts::KIND
      if row["kind"] == "discussion_link"
        target = DiscussionLink::TARGETS[data["type"]]
        unless target && ENGINES.include?(row["engine"]) && row["table"] == "discussion_links" &&
            refs.keys == [target] && row[target] == refs[target] &&
            data["signature"].is_a?(String) && /\A[a-f0-9]{64}\z/.match?(data["signature"]) &&
            (data["type"] == "board_pin" || data["source"])
          raise Invalid, "Invalid protected discussion link"
        end
        DiscussionLink.validate!(data.except("signature").merge(target => row[target]))
      end
      ProtectedForumRule.read(row) if row["kind"] == "forum_rule_original"
      CATALOGS[row["kind"]]&.read(row)
      NativePollMetadata.validate!(row) if row["kind"] == NativePollMetadata::KIND
      NativeMailDraftDeadline.validate!(row) if row["kind"] == NativeMailDraftDeadline::KIND
      if row["kind"] == "site_settings"
        unless ENGINES.include?(row["engine"]) && row["id"] == 1 && row["table"] == "board_settings" &&
            refs.empty? && data.keys.sort == %w[original written] &&
            data.values.all? { |value| value.is_a?(String) && value.bytesize.between?(2, 32_768) }
          raise Invalid, "Invalid native board settings"
        end
      end
      if row["kind"] == "member_contact"
        unless ENGINES.include?(row["engine"]) && row["table"] == "member_contacts" && id?(row["member"]) &&
            data.keys.sort == %w[added ignored installed owner peer snapshot target] && id?(data["peer"]) && row["member"] != data["peer"] &&
            timestamp?(data["added"]) && [nil, true, false].include?(data["ignored"]) && [true, false].include?(data["installed"]) &&
            %w[owner target snapshot].all? { |key| data[key].is_a?(String) && /\A[a-f0-9]{64}\z/.match?(data[key]) }
          raise Invalid, "Invalid protected contact"
        end
      end
      MemberEvidence.validate_history!(row) if row["kind"] == MemberEvidence::KIND
      SignatureRecord.validate_history!(row) if row["kind"] == SignatureRecord::KIND
      if row["kind"] == "member_display"
        unless ENGINES.include?(row["engine"]) && row["table"] == "member_display" &&
            row["member"] == row["id"] && data.keys.sort == %w[original owner written] &&
            data["owner"].is_a?(String) && /\A[a-f0-9]{64}\z/.match?(data["owner"]) &&
            %w[original written].all? { |key| data[key].is_a?(String) && data[key].bytesize <= 32_768 }
          raise Invalid, "Invalid native display settings"
        end
      end
      if row["kind"] == "quote_location"
        unless ENGINES.include?(row["engine"]) && row["table"] == "post_citations" &&
            id?(row["post"]) && id?(data["target"]) && data["target"] != row["post"] &&
            data["line"].is_a?(Integer) && data["line"].between?(1, BoardTransfer::MAX_LINE) &&
            data["column"].is_a?(Integer) && data["column"].between?(0, BoardTransfer::MAX_LINE) &&
            %w[text_sha256 target_sha256].all? { |key| data[key].is_a?(String) && /\A[a-f0-9]{64}\z/.match?(data[key]) }
          raise Invalid, "Invalid native quote location"
        end
      end
      if row["kind"] == "photo_location"
        unless %w[smf20 smf21].include?(row["engine"]) && row["table"] == "attachments" &&
            id?(row["post"]) && data["image"] == row["id"] && data["length"] == "[Photo attached below]".bytesize &&
            data["offset"].is_a?(Integer) && data["offset"].between?(0, BoardTransfer::MAX_LINE) &&
            %w[image_sha256 text_sha256].all? { |key| data[key].is_a?(String) && /\A[a-f0-9]{64}\z/.match?(data[key]) }
          raise Invalid, "Invalid native photo location"
        end
      end
      if row["kind"] == "rank_original"
        holder = row["member"] && data.keys == ["owner"] && data["owner"].is_a?(String) &&
          /\A[a-f0-9]{64}\z/.match?(data["owner"])
        definition = !row["member"] && data.keys.sort == %w[baseline source] && data["source"].is_a?(String) &&
          data.values.compact.all? { |value| value.is_a?(String) && value.bytesize <= 8192 }
        raise Invalid, "Invalid native rank history" unless row["table"] == "rank_titles" && (holder || definition)
      end
      if row["kind"] == "smf_icon_pair"
        pair = data.values_at("post_icon", "topic_icon")
        unless %w[smf20 smf21].include?(row["engine"]) && row["table"] == "messages" &&
            refs.keys.sort == %w[post topic] && refs == row.slice(*LINKS) && row["post"] == row["id"] &&
            data.keys.sort == %w[baseline post_icon topic_icon] && pair.first != pair.last &&
            pair.compact.all? { |icon| id?(icon) } && data["baseline"].is_a?(String) &&
            /\A[a-f0-9]{64}\z/.match?(data["baseline"])
          raise Invalid, "Invalid original icon assignments"
        end
      end
      if row["kind"] == "artwork_original"
        unless row["table"] == "artwork" && data.keys.sort == %w[baseline bytes fields set] &&
            data.values.all? { |value| value.is_a?(String) } && /\A[a-f0-9]{64}\z/.match?(data["baseline"]) &&
            data["fields"].bytesize <= 16_384 && data["set"].bytesize <= 64 && data["bytes"].bytesize <= 350_000
          raise Invalid, "Invalid native artwork archive"
        end
      end
      if row["kind"] == "evidence" && !row.key?("expires")
        raise Invalid, "Historical evidence must expire"
      end
      raise Invalid, "Oversized historical record" if JSON.generate(row).bytesize > 600 * 1024
      row
    end

    def self.mail_subject_table(engine)
      raise Invalid, "Unsupported mail subject profile" unless ENGINES.include?(engine)
      return "privatemessages" if engine == "mybb18"
      engine.start_with?("phpbb") ? "privmsgs" : "personal_messages"
    end

    def self.mail_subject_binding(row)
      require_relative "native_mail_identity"
      data = row.fetch("data")
      unless row["kind"] == "mail_subject" && row["table"] == mail_subject_table(row["engine"]) &&
          row["original"] == { "member" => row["member"] } && row.key?("expires") &&
          data.keys.sort == %w[binding subject] && MessageSubject.valid?(data["subject"]) && MessageSubject.present?(data["subject"]) &&
          data["binding"].is_a?(String) && data["binding"].bytesize < NativeMailIdentity::MAX_BYTES
        raise Invalid, "Invalid protected mail subject"
      end
      identity = NativeMailIdentity.validate!(JSON.parse(data["binding"], max_nesting: 6, allow_duplicate_key: false))
      unless identity.values_at("engine", "sender", "time") == row.values_at("engine", "member", "time") &&
          identity["ids"].first == row["id"]
        raise Invalid, "Mismatched protected mail subject"
      end
      identity
    rescue JSON::ParserError
      raise Invalid, "Unreadable protected mail subject"
    end

    def self.group_mail!(row)
      data = row.fetch("data")
      unless row["kind"] == "group_mail" && ENGINES.include?(row["engine"]) && row["table"] == "group_mail" &&
          row["original"] == { "member" => row["member"] } && data.keys.sort == %w[original participants] &&
          data["participants"].is_a?(String) && /\A[a-f0-9]{64}\z/.match?(data["participants"]) &&
          data["original"].is_a?(String)
        raise Invalid, "Invalid protected group letter"
      end
      mail = GroupMailRecord.validate!(JSON.parse(data["original"], max_nesting: 6, allow_duplicate_key: false))
      unless mail.values_at("sender", "id", "time", "imported_until") == row.values_at("member", "id", "time", "expires")
        raise Invalid, "Mismatched protected group letter"
      end
      mail
    rescue JSON::ParserError
      raise Invalid, "Unreadable protected group letter"
    end

    def self.remap(row)
      mapped = row.except(*LINKS)
      row.slice(*LINKS).each do |key, id|
        value = yield(key, id)
        mapped[key] = value if value
      end
      mapped
    end

    def self.expired?(row, now = Time.now.to_i)
      row.key?("expires") && row.fetch("expires") <= now
    end

    def self.id?(value) = value.is_a?(Integer) && value.between?(1, 2**63 - 1)
    def self.timestamp?(value) = value.is_a?(Integer) && value.between?(0, 4_294_967_295)
    def self.field?(key) = key.is_a?(String) && /\A[A-Za-z][A-Za-z0-9_]{0,63}\z/.match?(key)

    def self.scalar?(value)
      case value
      when String then value.valid_encoding? && !value.include?("\0")
      when Integer then value.between?(-(2**63), 2**64 - 1)
      when true, false, nil then true
      else false
      end
    end
  end
end
