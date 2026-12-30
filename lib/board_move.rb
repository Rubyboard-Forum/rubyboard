# Offline only. A private move joins the public discussion format with
# identity, tree, ballot, media and correspondence records from one snapshot.
module BoardMove
  Invalid = BoardTransfer::Invalid
  ENGINES = %w[phpbb30 phpbb31 phpbb32 phpbb33 mybb18 smf20 smf21].freeze
  FORMAT = "rubyboard-private/1"

  def self.preserve_message_reports? = transfer_option?("PRESERVE_MESSAGE_REPORTS")
  def self.preserve_visibility? = transfer_option?("PRESERVE_VISIBILITY")
  def self.preserve_notepads? = transfer_option?("PRESERVE_NOTEPADS")
  def self.preserve_staff_notes? = transfer_option?("PRESERVE_STAFF_NOTES")
  def self.restore_notepads? = transfer_option?("RESTORE_NOTEPADS")
  def self.restore_staff_notes? = transfer_option?("RESTORE_STAFF_NOTES")
  def self.preserve_hidden_polls? = transfer_option?("PRESERVE_HIDDEN_POLLS")
  def self.preserve_alerts? = transfer_option?("PRESERVE_ALERTS")
  def self.preserve_smf_cases? = transfer_option?("PRESERVE_SMF_CASES")
  def self.preserve_staff_history? = transfer_option?("PRESERVE_STAFF_HISTORY")
  def self.preserve_board_reads? = transfer_option?("PRESERVE_BOARD_READS")
  def self.restore_board_reads? = transfer_option?("RESTORE_BOARD_READS")
  def self.preserve_subscriptions? = transfer_option?("PRESERVE_SUBSCRIPTIONS")
  def self.preserve_crawlers? = transfer_option?("PRESERVE_CRAWLERS")
  def self.preserve_watches? = transfer_option?("PRESERVE_WATCHES")
  def self.restore_watches? = transfer_option?("RESTORE_WATCHES")
  def self.preserve_configuration? = transfer_option?("PRESERVE_CONFIGURATION")
  def self.preserve_community? = transfer_option?("PRESERVE_COMMUNITY")
  def self.restore_topic_ratings? = transfer_option?("RESTORE_TOPIC_RATINGS")
  def self.preserve_access? = transfer_option?("PRESERVE_ACCESS")
  def self.preserve_inbox_records? = transfer_option?("PRESERVE_INBOX_RECORDS")
  def self.preserve_notices? = transfer_option?("PRESERVE_NOTICES")
  def self.preserve_reasons? = transfer_option?("PRESERVE_REASONS")
  def self.preserve_activity? = transfer_option?("PRESERVE_ACTIVITY")
  def self.preserve_smiley_catalog? = transfer_option?("PRESERVE_SMILEY_CATALOG")
  def self.restore_activity? = transfer_option?("RESTORE_ACTIVITY")

  def self.restore_post_smileys? = transfer_option?("RESTORE_POST_SMILEYS")
  def self.restore_mail_smileys? = transfer_option?("RESTORE_MAIL_SMILEYS")
  def self.preserve_mail_receipts? = transfer_option?("PRESERVE_MAIL_RECEIPTS")
  def self.restore_mail_receipts? = transfer_option?("RESTORE_MAIL_RECEIPTS")
  def self.restore_post_likes? = transfer_option?("RESTORE_POST_LIKES")
  def self.restore_help? = transfer_option?("RESTORE_HELP")
  def self.restore_notices? = transfer_option?("RESTORE_NOTICES")
  def self.restore_holidays? = transfer_option?("RESTORE_HOLIDAYS")

  def self.activity_catalog = selected_catalog("ACTIVITY_CATALOG")
  def self.help_catalog = selected_catalog("HELP_CATALOG")
  def self.notice_catalog = selected_catalog("NOTICE_CATALOG")
  def self.holiday_catalog = selected_catalog("HOLIDAY_CATALOG")

  def self.selected_catalog(name)
    value = ENV[name]
    return nil if value.nil?
    raise Invalid, "Use a saved #{name} ID" unless /\A[a-f0-9]{32}\z/.match?(value)
    value
  end
  private_class_method :selected_catalog

  def self.preserve_calendar? = transfer_option?("PRESERVE_CALENDAR")
  def self.preserve_help? = transfer_option?("PRESERVE_HELP")

  def self.preserve_forum_rules? = transfer_option?("PRESERVE_FORUM_RULES")
  def self.restore_forum_rules? = transfer_option?("RESTORE_FORUM_RULES")

  def self.transfer_option?(name)
    choice = ENV.fetch(name, "no")
    raise Invalid, "Use #{name}=yes or no" unless %w[yes no].include?(choice)
    choice == "yes"
  end
  private_class_method :transfer_option?

  # Keeping a source file can retain metadata stripped from the displayed
  # JPEG. Always require a separate choice for each stage of the move.
  def self.preserve_image_originals?
    choice = ENV.fetch("PRESERVE_IMAGE_ORIGINALS", "no")
    raise Invalid, "Use PRESERVE_IMAGE_ORIGINALS=yes or no" unless %w[yes no].include?(choice)
    choice == "yes"
  end

  # SMF 2.0 needs a complete draft archive. phpBB can store the writing
  # itself and needs only the unsent addresses, reply and expiry.
  def self.draft_history?(engine)
    engine == "smf20" || %w[phpbb30 phpbb31 phpbb32 phpbb33].include?(engine)
  end

  def self.preserve_drafts?
    choice = ENV.fetch("PRESERVE_DRAFTS", "no")
    raise Invalid, "Use PRESERVE_DRAFTS=yes or no" unless %w[yes no].include?(choice)
    if choice == "yes" && ENV["HISTORY_KEY_FILE"].to_s.empty?
      raise Invalid, "Set HISTORY_KEY_FILE to preserve private draft history"
    end
    choice == "yes"
  end

  def self.preserve_hidden_files?
    choice = ENV.fetch("PRESERVE_HIDDEN_FILES", "no")
    raise Invalid, "Use PRESERVE_HIDDEN_FILES=yes or no" unless %w[yes no].include?(choice)
    if choice == "yes" && ENV["HISTORY_KEY_FILE"].to_s.empty?
      raise Invalid, "Set HISTORY_KEY_FILE to retain files with historical posts"
    end
    choice == "yes"
  end

  def self.preserve_post_files?
    choice = ENV.fetch("PRESERVE_POST_FILES", "no")
    raise Invalid, "Use PRESERVE_POST_FILES=yes or no" unless %w[yes no].include?(choice)
    choice == "yes"
  end

  # Older packages carried no proof that an imported member accepted mail.
  def self.receive_private_messages?(row)
    value = row.fetch("receive_private_messages", false)
    raise Invalid, "Invalid private message preference" unless value == true || value == false
    value && row["status"] != "guest"
  end
end
