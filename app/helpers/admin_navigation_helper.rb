module AdminNavigationHelper
  def admin_sections
    board = [
      [t("admin_navigation.forums"), administration_path, :forums, controller_path == "administration"],
      [t("forum_rules.title"), admin_forum_rules_path, :posts, controller_path == "admin/forum_rules"],
      [t("admin_navigation.settings"), admin_board_settings_path, :settings, controller_path == "admin/board_settings"],
      [t("admin_navigation.extensions"), admin_extensions_path, :star, %w[admin/extensions admin/extension_replacements admin/theme_templates].include?(controller_path)]
    ]
    people = [
      [t("admin_navigation.registration"), registration_settings_path, :posts, controller_path == "registration_settings"],
      [t("club_fields.title"), admin_profile_fields_path, :members, controller_path == "admin/profile_fields"],
      [t("admin_navigation.ranks"), admin_ranks_path, :star, controller_path == "admin/ranks"],
      [t("admin_navigation.groups"), admin_groups_path, :members, controller_path == "admin/groups"],
      [t("admin_navigation.permissions"), admin_permissions_path, :check, controller_path == "admin/permissions" && action_name != "preview"],
      [t("admin_navigation.preview"), admin_preview_path, :search, current_page?(admin_preview_path)]
    ]
    if RegistrationSetting.invitations?
      people.insert(1, [t("admin_navigation.invitations"), invitations_path, :link, controller_path == "invitations"])
    end
    safety = [
      [t("spam_staff.center.post_reports"), moderation_reports_path, :forums, controller_path == "moderation/reports"],
      [t("admin_reasons.title"), admin_report_reasons_path, :posts, %w[admin/report_reasons admin/imported_reasons].include?(controller_path)],
      [t("admin_navigation.pending"), post_reviews_path, :posts, controller_path == "post_reviews"],
      [t("admin_navigation.restrictions"), admin_sanctions_path, :members, controller_path == "admin/sanctions"],
      [t("admin_navigation.log"), moderation_log_path, :list, controller_path == "moderation_events"]
    ]
    safety.unshift([t("spam_staff.center.title"), moderation_center_path, :forums, current_page?(moderation_center_path)])
    safety.unshift([t("admin_navigation.spam"), admin_spam_settings_path, :settings, %w[admin/spam_settings admin/spam_rules admin/spam_tests].include?(controller_path)])
    tools = [
      [t("admin_navigation.usage"), admin_usage_path, :list, controller_path == "admin/usage"],
      [t("admin_navigation.transfer"), admin_transfer_path, :list, %w[admin/transfers admin/archive_identities admin/import_audits admin/import_access admin/import_access_comparisons admin/import_access_rehearsals admin/imported_histories admin/imported_activities admin/imported_calendars admin/imported_notices admin/imported_smileys admin/imported_help admin/attachments admin/imported_site_settings admin/forum_artworks admin/imported_ranks].include?(controller_path)]
    ]
    { t("admin_navigation.board") => board, t("admin_navigation.members") => people, t("admin_navigation.moderation") => safety, t("admin_navigation.maintenance") => tools }
  end
end
