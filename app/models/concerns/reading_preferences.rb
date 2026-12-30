module ReadingPreferences
  extend ActiveSupport::Concern

  THEMES = %w[classic blue midnight].freeze
  LOCALES = %w[en en-GB es-ES].freeze
  ALERT_FIELDS = { "mention" => :alert_on_mention, "reply" => :alert_on_reply,
    "new_topic" => :alert_on_new_topic }.freeze
  MEDIA_FIELDS = %i[show_images show_videos show_signatures show_avatars].freeze
  ONLINE_WINDOW = 10.minutes

  included do
    # Keep the existing display in the pre-migration upgrade rehearsal.
    MEDIA_FIELDS.each { |field| attribute field, :boolean, default: true }
    validate :available_theme, if: :will_save_change_to_theme?
    validates :locale, inclusion: { in: LOCALES }
  end

  def available_theme
    return if THEMES.include?(theme) || BoardExtension.for_preference(theme)&.valid_options?

    errors.add(:theme, :inclusion)
  end

  def alert_choices
    ALERT_FIELDS.transform_values { |field| self[field] == true }
  end

  class_methods do
    # The pre-upgrade board delivered all three in-app alert types.
    # Preserve that behavior when rehearsing an upgrade or rollback.
    def receiving_alert(reason)
      field = ALERT_FIELDS.fetch(reason)
      column_names.include?(field.to_s) ? where(field => true) : all
    end

    # Reuse the Devices timestamp. Never expose a device, page or exact time.
    def online_for(viewer)
      return none unless viewer&.login_allowed?

      recent = Session.active.where("last_seen_at > ?", ONLINE_WINDOW.ago)
      directory.unsuspended.where(show_online: true, id: recent.select(:member_id))
        .where.not(password_digest: nil)
        .where.not(id: MessageBlock.where(member: viewer).select(:blocked_id))
        .where.not(id: MessageBlock.where(blocked: viewer).select(:member_id))
    end
  end
end
