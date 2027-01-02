# This file is auto-generated from the current state of the database. Instead
# of editing this file, please use the migrations feature of Active Record to
# incrementally modify your database, and then regenerate this schema definition.
#
# This file is the source Rails uses to define your schema when running `bin/rails
# db:schema:load`. When creating a new database, `bin/rails db:schema:load` tends to
# be faster and is potentially less error prone than running all of your
# migrations from scratch. Old migrations may fail to apply correctly if those
# migrations use external dependencies or application code.
#
# It's strongly recommended that you check this file into your version control system.

ActiveRecord::Schema[8.1].define(version: 2027_01_02_121000) do
  # These are extensions that must be enabled in order to support this database
  enable_extension "pg_catalog.plpgsql"

  create_table "account_mail_attempts", force: :cascade do |t|
    t.string "recipient_key", limit: 64, null: false
    t.string "source_key", limit: 64, null: false
    t.string "sender_key", limit: 64
    t.datetime "attempted_at", null: false
    t.index ["attempted_at"], name: "index_account_mail_attempts_on_attempted_at"
  end

  create_table "addon_links", force: :cascade do |t|
    t.bigint "board_extension_id", null: false
    t.bigint "forum_id", null: false
    t.bigint "topic_id"
    t.bigint "post_id"
    t.string "name", limit: 40, null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["board_extension_id", "forum_id", "name"], name: "addon_forum_keys", unique: true, where: "(topic_id IS NULL)"
    t.index ["board_extension_id", "topic_id", "name"], name: "addon_topic_keys", unique: true, where: "(topic_id IS NOT NULL)"
    t.index ["board_extension_id"], name: "index_addon_links_on_board_extension_id"
    t.index ["forum_id"], name: "index_addon_links_on_forum_id"
    t.index ["post_id"], name: "index_addon_links_on_post_id"
    t.index ["topic_id"], name: "index_addon_links_on_topic_id"
    t.check_constraint "post_id IS NULL OR topic_id IS NOT NULL", name: "addon_post_needs_topic"
  end

  create_table "alert_mails", force: :cascade do |t|
    t.bigint "member_id", null: false
    t.string "frequency", default: "off", null: false
    t.string "address_digest", null: false
    t.string "nonce", null: false
    t.integer "through_id", default: 0, null: false
    t.integer "batch_end"
    t.datetime "due_at"
    t.string "lease"
    t.integer "failures", default: 0, null: false
    t.datetime "bounced_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["due_at"], name: "index_alert_mails_on_due_at"
    t.index ["member_id"], name: "index_alert_mails_on_member_id", unique: true
    t.check_constraint "bounced_at IS NULL OR frequency::text = 'off'::text"
    t.check_constraint "frequency::text = ANY (ARRAY['off'::character varying::text, 'hourly'::character varying::text, 'daily'::character varying::text])"
  end

  create_table "alerts", force: :cascade do |t|
    t.bigint "member_id", null: false
    t.bigint "post_id", null: false
    t.string "reason", null: false
    t.datetime "read_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["member_id", "post_id"], name: "index_alerts_on_member_id_and_post_id", unique: true
    t.index ["member_id", "read_at"], name: "index_alerts_on_member_id_and_read_at"
    t.index ["post_id"], name: "index_alerts_on_post_id"
    t.check_constraint "reason::text = ANY (ARRAY['mention'::character varying::text, 'reply'::character varying::text, 'new_topic'::character varying::text])", name: "valid_alert_reason"
  end

  create_table "archive_identities", force: :cascade do |t|
    t.bigint "member_id", null: false
    t.text "contact"
    t.text "signature"
    t.string "status", null: false
    t.datetime "claimed_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.bigint "reviewer_id"
    t.datetime "reviewed_at"
    t.string "claim_digest"
    t.datetime "claim_expires_at"
    t.datetime "reviewed_version"
    t.text "display_settings"
    t.boolean "signature_hidden", default: false, null: false
    t.text "earlier_name"
    t.text "stored_account_fields"
    t.boolean "standing_review_required", default: false, null: false
    t.index ["claim_digest"], name: "index_archive_identities_on_claim_digest", unique: true
    t.index ["member_id"], name: "index_archive_identities_on_member_id", unique: true
    t.index ["reviewer_id"], name: "index_archive_identities_on_reviewer_id"
    t.index ["standing_review_required", "claimed_at", "id"], name: "index_archive_standing_queue"
  end

  create_table "avatars", force: :cascade do |t|
    t.bigint "member_id", null: false
    t.binary "jpeg_data", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.binary "animation_data"
    t.index ["member_id"], name: "index_avatars_on_member_id", unique: true
  end

  create_table "board_extensions", force: :cascade do |t|
    t.string "slug", null: false
    t.string "kind", null: false
    t.json "manifest", null: false
    t.boolean "active", default: false, null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.boolean "member_choice", default: false, null: false
    t.string "server_key", limit: 40
    t.bigint "template_parent_id"
    t.json "template_overrides", default: {}, null: false
    t.index ["kind"], name: "index_board_extensions_on_kind", unique: true, where: "((active = true) AND ((kind)::text = 'theme'::text))"
    t.index ["server_key"], name: "index_board_extensions_on_server_key", unique: true
    t.index ["slug"], name: "index_board_extensions_on_slug", unique: true
    t.index ["template_parent_id"], name: "index_board_extensions_on_template_parent_id"
  end

  create_table "board_settings", force: :cascade do |t|
    t.string "name", default: "RubyBoard", null: false
    t.string "tagline", default: "Community forums", null: false
    t.text "announcement", default: "", null: false
    t.string "time_zone", default: "UTC", null: false
    t.integer "topics_per_page", default: 30, null: false
    t.integer "posts_per_page", default: 10, null: false
    t.integer "lock_version", default: 0, null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.boolean "read_only", default: false, null: false
    t.boolean "review_first_post", default: false, null: false
    t.integer "links_per_post", default: 10, null: false
    t.integer "posts_per_minute", default: 10, null: false
    t.datetime "maintenance_starts_at"
    t.datetime "maintenance_ends_at"
    t.string "abuse_contact_email", limit: 254, default: "", null: false
    t.boolean "post_thanks_enabled", default: false, null: false
    t.boolean "public_indexing", default: false, null: false
    t.check_constraint "id = 1", name: "single_board_settings_row"
    t.check_constraint "maintenance_starts_at IS NULL AND maintenance_ends_at IS NULL OR maintenance_starts_at IS NOT NULL AND maintenance_ends_at IS NOT NULL AND maintenance_starts_at < maintenance_ends_at", name: "valid_board_maintenance_window"
    t.check_constraint "topics_per_page >= 1 AND topics_per_page <= 100 AND posts_per_page >= 1 AND posts_per_page <= 100", name: "valid_board_page_sizes"
  end

  create_table "categories", force: :cascade do |t|
    t.string "name", null: false
    t.integer "position"
    t.string "icon", default: "auto", null: false
  end

  create_table "chat_lines", force: :cascade do |t|
    t.bigint "board_extension_id", null: false
    t.bigint "member_id", null: false
    t.text "body", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["board_extension_id", "created_at"], name: "index_chat_lines_on_board_extension_id_and_created_at"
    t.index ["board_extension_id"], name: "index_chat_lines_on_board_extension_id"
    t.index ["member_id"], name: "index_chat_lines_on_member_id"
  end

  create_table "conversation_archives", force: :cascade do |t|
    t.bigint "member_id", null: false
    t.bigint "peer_id", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["member_id", "peer_id"], name: "index_conversation_archives_on_member_id_and_peer_id", unique: true
    t.index ["peer_id"], name: "index_conversation_archives_on_peer_id"
    t.check_constraint "member_id <> peer_id", name: "conversation_archive_pair"
  end

  create_table "conversation_ignores", force: :cascade do |t|
    t.bigint "member_id", null: false
    t.bigint "peer_id", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["member_id", "peer_id"], name: "index_conversation_ignores_on_member_id_and_peer_id", unique: true
    t.index ["peer_id"], name: "index_conversation_ignores_on_peer_id"
    t.check_constraint "member_id <> peer_id", name: "conversation_ignore_pair"
  end

  create_table "draft_files", force: :cascade do |t|
    t.bigint "draft_id", null: false
    t.text "name", null: false
    t.text "sha256", null: false
    t.text "encoded_data", null: false
    t.text "comment"
    t.integer "byte_size", null: false
    t.datetime "released_at"
    t.integer "lock_version", default: 0, null: false
    t.string "review_generation"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.bigint "download_count", default: 0, null: false
    t.index ["draft_id"], name: "index_draft_files_on_draft_id"
  end

  create_table "draft_photos", force: :cascade do |t|
    t.bigint "draft_id"
    t.bigint "post_review_id"
    t.text "alt_text"
    t.text "encoded_data", null: false
    t.text "encoded_thumbnail"
    t.integer "thumbnail_size", default: 0, null: false
    t.integer "byte_size", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["draft_id"], name: "index_draft_photos_on_draft_id"
    t.index ["post_review_id"], name: "index_draft_photos_on_post_review_id"
    t.check_constraint "(draft_id IS NULL) <> (post_review_id IS NULL)", name: "one_private_photo_parent"
    t.check_constraint "byte_size >= 1 AND byte_size <= 5242880", name: "private_photo_size"
  end

  create_table "drafts", force: :cascade do |t|
    t.bigint "member_id", null: false
    t.string "destination_type", null: false
    t.bigint "destination_id", null: false
    t.string "subject", default: "", null: false
    t.text "body", default: "", null: false
    t.string "version", null: false
    t.string "submission_key", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.string "markup", default: "plain", null: false
    t.text "poll_question"
    t.text "poll_options"
    t.text "poll_days"
    t.boolean "imported", default: false, null: false
    t.datetime "expires_at"
    t.text "smf_presentation"
    t.text "reply_context"
    t.index ["destination_type", "destination_id"], name: "index_drafts_on_destination"
    t.index ["expires_at"], name: "index_drafts_on_expires_at"
    t.index ["member_id", "destination_type", "destination_id"], name: "one_working_draft_per_destination", unique: true, where: "(imported = false)"
    t.index ["member_id"], name: "index_drafts_on_member_id"
  end

  create_table "forum_artwork_links", force: :cascade do |t|
    t.bigint "forum_artwork_id", null: false
    t.bigint "topic_id"
    t.bigint "post_id"
    t.index ["forum_artwork_id"], name: "index_forum_artwork_links_on_forum_artwork_id"
    t.index ["post_id"], name: "index_forum_artwork_links_on_post_id", unique: true
    t.index ["topic_id"], name: "index_forum_artwork_links_on_topic_id", unique: true
    t.check_constraint "(topic_id IS NULL) <> (post_id IS NULL)", name: "one_artwork_target"
  end

  create_table "forum_artwork_variants", force: :cascade do |t|
    t.bigint "forum_artwork_id", null: false
    t.string "smiley_set", null: false
    t.text "encoded_original", null: false
    t.integer "byte_size", null: false
    t.index ["forum_artwork_id", "smiley_set"], name: "idx_on_forum_artwork_id_smiley_set_fc7496d017", unique: true
    t.index ["forum_artwork_id"], name: "index_forum_artwork_variants_on_forum_artwork_id"
  end

  create_table "forum_artworks", force: :cascade do |t|
    t.string "source", null: false
    t.string "kind", null: false
    t.integer "original_id", null: false
    t.bigint "forum_id"
    t.string "label", null: false
    t.json "codes", null: false
    t.integer "position", null: false
    t.integer "picker_row", null: false
    t.boolean "visible", null: false
    t.boolean "popup", default: false, null: false
    t.string "smiley_set"
    t.text "encoded_original", null: false
    t.integer "byte_size", null: false
    t.binary "preview", null: false
    t.datetime "enabled_at"
    t.index ["forum_id"], name: "index_forum_artworks_on_forum_id"
    t.index ["kind", "enabled_at"], name: "index_forum_artworks_on_kind_and_enabled_at"
    t.index ["source", "kind", "original_id"], name: "index_forum_artworks_on_source_and_kind_and_original_id", unique: true
  end

  create_table "forum_bans", force: :cascade do |t|
    t.bigint "forum_id", null: false
    t.bigint "member_id", null: false
    t.bigint "moderation_event_id", null: false
    t.datetime "expires_at"
    t.datetime "lifted_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["forum_id"], name: "index_forum_bans_on_forum_id"
    t.index ["member_id", "forum_id"], name: "index_forum_bans_on_member_id_and_forum_id", unique: true
    t.index ["member_id"], name: "index_forum_bans_on_member_id"
    t.index ["moderation_event_id"], name: "index_forum_bans_on_moderation_event_id"
  end

  create_table "forum_grants", force: :cascade do |t|
    t.bigint "forum_id", null: false
    t.bigint "group_id"
    t.string "audience", null: false
    t.boolean "can_view", default: false, null: false
    t.boolean "can_read", default: false, null: false
    t.boolean "can_create_topic", default: false, null: false
    t.boolean "can_reply", default: false, null: false
    t.boolean "can_edit", default: false, null: false
    t.boolean "can_moderate", default: false, null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["forum_id", "audience"], name: "unique_general_grant", unique: true, where: "(group_id IS NULL)"
    t.index ["forum_id", "group_id"], name: "unique_group_grant", unique: true, where: "(group_id IS NOT NULL)"
    t.index ["group_id"], name: "index_forum_grants_on_group_id"
    t.check_constraint "NOT (can_create_topic OR can_reply OR can_edit OR can_moderate) OR can_read AND audience::text <> 'guests'::text", name: "write_requires_member_read"
    t.check_constraint "NOT can_moderate OR audience::text = 'group'::text", name: "moderate_requires_group"
    t.check_constraint "NOT can_read OR can_view", name: "read_requires_view"
    t.check_constraint "audience::text = 'group'::text AND group_id IS NOT NULL OR (audience::text = ANY (ARRAY['members'::character varying::text, 'guests'::character varying::text])) AND group_id IS NULL", name: "valid_grant_audience"
  end

  create_table "forum_mutes", force: :cascade do |t|
    t.bigint "member_id", null: false
    t.bigint "forum_id", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["forum_id"], name: "index_forum_mutes_on_forum_id"
    t.index ["member_id", "forum_id"], name: "index_forum_mutes_on_member_id_and_forum_id", unique: true
  end

  create_table "forum_rules", force: :cascade do |t|
    t.bigint "forum_id"
    t.string "source"
    t.string "scope", null: false
    t.string "engine", null: false
    t.integer "origin_id", null: false
    t.text "label", null: false
    t.text "original", null: false
    t.text "pending_presentation"
    t.text "prepared_presentation"
    t.text "published_presentation"
    t.integer "lock_version", default: 0, null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["forum_id"], name: "index_forum_rules_on_forum_id", unique: true
    t.index ["source", "engine", "scope", "origin_id"], name: "index_forum_rules_on_original_identity"
    t.check_constraint "scope::text = 'discussion'::text AND forum_id IS NOT NULL OR scope::text <> 'discussion'::text AND forum_id IS NULL", name: "forum_rules_valid_scope"
  end

  create_table "forum_watches", force: :cascade do |t|
    t.bigint "member_id", null: false
    t.bigint "forum_id", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["forum_id"], name: "index_forum_watches_on_forum_id"
    t.index ["member_id", "forum_id"], name: "index_forum_watches_on_member_id_and_forum_id", unique: true
  end

  create_table "forums", force: :cascade do |t|
    t.bigint "category_id", null: false
    t.string "name", null: false
    t.string "description", null: false
    t.bigint "parent_id"
    t.integer "position"
    t.string "access_mode", default: "inherit", null: false
    t.integer "slow_mode_seconds", default: 0, null: false
    t.index ["category_id"], name: "index_forums_on_category_id"
    t.index ["parent_id"], name: "index_forums_on_parent_id"
    t.check_constraint "access_mode::text = ANY (ARRAY['inherit'::character varying::text, 'public'::character varying::text, 'members'::character varying::text, 'groups'::character varying::text, 'staff'::character varying::text])", name: "valid_forum_access_mode"
  end

  create_table "groups", force: :cascade do |t|
    t.string "name", null: false
    t.string "color", default: "#315d96", null: false
    t.string "badge", default: "", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index "lower((name)::text)", name: "unique_group_name", unique: true
  end

  create_table "historical_poll_votes", force: :cascade do |t|
    t.bigint "poll_id", null: false
    t.bigint "member_id", null: false
    t.integer "choice", null: false
    t.index ["member_id"], name: "index_historical_poll_votes_on_member_id"
    t.index ["poll_id", "member_id", "choice"], name: "unique_historical_poll_choice", unique: true
    t.check_constraint "choice >= 1 AND choice <= 255", name: "historical_poll_choice_range"
  end

  create_table "historical_post_edits", force: :cascade do |t|
    t.bigint "post_id", null: false
    t.bigint "editor_id"
    t.datetime "edited_at", null: false
    t.integer "edit_count", null: false
    t.text "reason"
    t.index ["editor_id"], name: "index_historical_post_edits_on_editor_id"
    t.index ["post_id"], name: "index_historical_post_edits_on_post_id"
    t.check_constraint "edit_count >= 1", name: "positive_historical_edit_count"
  end

  create_table "historical_report_reopenings", force: :cascade do |t|
    t.string "report_key", limit: 64, null: false
    t.string "record_key", limit: 64, null: false
    t.bigint "imported_history_id"
    t.bigint "report_id"
    t.bigint "reopened_by_id"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["imported_history_id"], name: "index_historical_report_reopenings_on_imported_history_id", unique: true
    t.index ["reopened_by_id"], name: "index_historical_report_reopenings_on_reopened_by_id"
    t.index ["report_id"], name: "index_historical_report_reopenings_on_report_id", unique: true
    t.index ["report_key"], name: "index_historical_report_reopenings_on_report_key", unique: true
  end

  create_table "import_references", force: :cascade do |t|
    t.string "source", null: false
    t.string "kind", null: false
    t.integer "original_id", null: false
    t.integer "local_id", null: false
    t.string "original_name"
    t.index ["kind", "local_id"], name: "index_import_references_on_kind_and_local_id"
    t.index ["source", "kind", "original_id"], name: "index_import_references_on_source_and_kind_and_original_id", unique: true
  end

  create_table "imported_access_records", force: :cascade do |t|
    t.string "source", null: false
    t.string "kind", null: false
    t.integer "position", null: false
    t.integer "local_group_id"
    t.integer "local_member_id"
    t.integer "local_forum_id"
    t.text "payload", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["source", "kind"], name: "index_imported_access_records_on_source_and_kind"
    t.index ["source", "position"], name: "index_imported_access_records_on_source_and_position", unique: true
  end

  create_table "imported_activity_records", force: :cascade do |t|
    t.string "source", null: false
    t.string "engine", null: false
    t.string "catalog", null: false
    t.string "kind", null: false
    t.bigint "origin_id", null: false
    t.text "fields", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["catalog", "source", "kind", "origin_id"], name: "index_imported_activity_on_original_identity", unique: true
    t.index ["source"], name: "index_imported_activity_records_on_source"
    t.check_constraint "origin_id > 0 AND (kind::text = 'daily'::text AND (engine::text = ANY (ARRAY['smf20'::character varying::text, 'smf21'::character varying::text])) OR kind::text = 'totals'::text AND engine::text = 'mybb18'::text)", name: "imported_activity_valid_key"
  end

  create_table "imported_calendar_records", force: :cascade do |t|
    t.string "source", null: false
    t.string "engine", null: false
    t.string "catalog", null: false
    t.string "kind", null: false
    t.bigint "origin_id", null: false
    t.text "fields", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["catalog", "source", "kind", "origin_id"], name: "index_imported_calendar_on_original_identity", unique: true
    t.index ["source"], name: "index_imported_calendar_records_on_source"
    t.check_constraint "(kind::text = ANY (ARRAY['holiday'::character varying::text, 'event'::character varying::text, 'calendar'::character varying::text, 'setting'::character varying::text, 'policy'::character varying::text])) AND origin_id > 0", name: "imported_calendar_valid_key"
  end

  create_table "imported_help_records", force: :cascade do |t|
    t.string "source", null: false
    t.string "engine", null: false
    t.string "catalog", null: false
    t.string "kind", null: false
    t.integer "origin_id", null: false
    t.text "fields", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["catalog", "source", "kind", "origin_id"], name: "index_imported_help_on_original_identity", unique: true
    t.index ["source"], name: "index_imported_help_records_on_source"
    t.check_constraint "(kind::text = ANY (ARRAY['section'::character varying::text, 'document'::character varying::text])) AND origin_id >= 1 AND origin_id <= 65535", name: "imported_help_valid_key"
  end

  create_table "imported_histories", force: :cascade do |t|
    t.string "source", null: false
    t.string "origin", null: false
    t.string "engine", null: false
    t.string "kind", null: false
    t.string "original_table", null: false
    t.integer "original_id", null: false
    t.datetime "occurred_at"
    t.datetime "expires_at"
    t.text "payload", null: false
    t.bigint "actor_id"
    t.bigint "member_id"
    t.bigint "forum_id"
    t.bigint "topic_id"
    t.bigint "post_id"
    t.boolean "pending_file", default: false, null: false
    t.integer "byte_size"
    t.string "reopened_report_key", limit: 64
    t.string "reopened_predecessor_key", limit: 64
    t.index ["byte_size"], name: "index_imported_histories_on_byte_size", where: "(byte_size IS NOT NULL)"
    t.index ["expires_at"], name: "index_imported_histories_on_expires_at"
    t.index ["post_id", "kind", "member_id"], name: "index_imported_histories_on_post_id_and_kind_and_member_id"
    t.index ["reopened_predecessor_key"], name: "history_reopened_predecessor_key"
    t.index ["reopened_report_key"], name: "history_reopened_report_key"
    t.index ["source", "kind", "occurred_at", "id"], name: "history_by_source"
    t.index ["source", "origin", "original_table", "original_id"], name: "history_identity", unique: true
  end

  create_table "imported_image_originals", force: :cascade do |t|
    t.bigint "post_image_id"
    t.bigint "avatar_id"
    t.bigint "member_id", null: false
    t.integer "byte_size", null: false
    t.text "sha256", null: false
    t.text "binding_digest", null: false
    t.text "encoded_data", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["avatar_id"], name: "index_imported_image_originals_on_avatar_id", unique: true
    t.index ["member_id"], name: "index_imported_image_originals_on_member_id"
    t.index ["post_image_id"], name: "index_imported_image_originals_on_post_image_id", unique: true
    t.check_constraint "(post_image_id IS NULL) <> (avatar_id IS NULL)", name: "one_original_image_parent"
    t.check_constraint "byte_size >= 1 AND byte_size <= 5242880", name: "original_image_size"
  end

  create_table "imported_inbox_records", force: :cascade do |t|
    t.bigint "member_id", null: false
    t.bigint "peer_id"
    t.string "source", null: false
    t.string "engine", null: false
    t.string "catalog", null: false
    t.string "kind", null: false
    t.integer "origin_id", null: false
    t.text "fields", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["catalog", "origin_id"], name: "index_imported_inbox_records_on_catalog_and_origin_id", unique: true
    t.index ["member_id"], name: "index_imported_inbox_records_on_member_id"
    t.index ["peer_id"], name: "index_imported_inbox_records_on_peer_id"
    t.index ["source"], name: "index_imported_inbox_records_on_source"
    t.check_constraint "origin_id > 0 AND (kind::text = 'rule'::text AND (engine::text = ANY (ARRAY['phpbb30'::character varying::text, 'phpbb31'::character varying::text, 'phpbb32'::character varying::text, 'phpbb33'::character varying::text, 'smf20'::character varying::text, 'smf21'::character varying::text])) AND peer_id IS NULL OR kind::text = 'buddy_request'::text AND engine::text = 'mybb18'::text AND peer_id IS NOT NULL AND member_id <> peer_id)", name: "imported_inbox_participants"
  end

  create_table "imported_mail_drafts", force: :cascade do |t|
    t.bigint "member_id", null: false
    t.text "subject", null: false
    t.text "body", null: false
    t.text "addresses", null: false
    t.bigint "private_message_id"
    t.bigint "imported_message_id"
    t.datetime "expires_at", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["expires_at"], name: "index_imported_mail_drafts_on_expires_at"
    t.index ["imported_message_id"], name: "index_imported_mail_drafts_on_imported_message_id"
    t.index ["member_id"], name: "index_imported_mail_drafts_on_member_id"
    t.index ["private_message_id"], name: "index_imported_mail_drafts_on_private_message_id"
    t.check_constraint "private_message_id IS NULL OR imported_message_id IS NULL", name: "one_draft_reply"
  end

  create_table "imported_mail_files", force: :cascade do |t|
    t.bigint "imported_message_id", null: false
    t.text "name", null: false
    t.text "sha256", null: false
    t.text "encoded_data", null: false
    t.text "comment"
    t.integer "byte_size", null: false
    t.datetime "released_at"
    t.integer "lock_version", default: 0, null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.string "review_generation"
    t.bigint "download_count", default: 0, null: false
    t.index ["imported_message_id"], name: "index_imported_mail_files_on_imported_message_id"
  end

  create_table "imported_mail_filings", force: :cascade do |t|
    t.bigint "imported_message_id", null: false
    t.bigint "imported_mail_folder_id", null: false
    t.boolean "sent", null: false
    t.index ["imported_mail_folder_id", "sent", "imported_message_id"], name: "imported_mail_folder_contents", unique: true
    t.index ["imported_message_id"], name: "index_imported_mail_filings_on_imported_message_id"
  end

  create_table "imported_mail_folders", force: :cascade do |t|
    t.bigint "member_id", null: false
    t.text "name", null: false
    t.boolean "declared", default: false, null: false
    t.index ["member_id"], name: "index_imported_mail_folders_on_member_id"
  end

  create_table "imported_mail_groups", force: :cascade do |t|
    t.bigint "imported_message_id", null: false
    t.bigint "group_id"
    t.text "name", null: false
    t.boolean "blind", null: false
    t.index ["group_id"], name: "index_imported_mail_groups_on_group_id"
    t.index ["imported_message_id"], name: "index_imported_mail_groups_on_imported_message_id"
  end

  create_table "imported_messages", force: :cascade do |t|
    t.bigint "sender_id", null: false
    t.boolean "sent_copy", null: false
    t.text "subject"
    t.text "body", null: false
    t.datetime "expires_at", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.text "sent_state"
    t.text "source_details"
    t.index ["expires_at"], name: "index_imported_messages_on_expires_at"
    t.index ["sender_id", "sent_copy", "created_at"], name: "idx_on_sender_id_sent_copy_created_at_e555719ef9"
    t.index ["sender_id"], name: "index_imported_messages_on_sender_id"
  end

  create_table "imported_notice_records", force: :cascade do |t|
    t.string "source", null: false
    t.string "engine", null: false
    t.string "catalog", null: false
    t.string "kind", null: false
    t.integer "origin_id", null: false
    t.text "fields", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["catalog", "source", "kind", "origin_id"], name: "index_imported_notice_on_identity", unique: true
    t.index ["source"], name: "index_imported_notice_records_on_source"
    t.check_constraint "(engine::text = ANY (ARRAY['phpbb31'::character varying::text, 'phpbb32'::character varying::text, 'phpbb33'::character varying::text])) AND (kind::text = 'notice'::text AND origin_id = 1 OR kind::text = 'part'::text AND origin_id >= 1 AND origin_id <= 129)", name: "imported_notice_valid_key"
  end

  create_table "imported_profile_values", force: :cascade do |t|
    t.bigint "member_id", null: false
    t.string "engine", null: false
    t.string "field", null: false
    t.text "label", null: false
    t.text "value", null: false
    t.string "fingerprint", null: false
    t.boolean "personal", default: false, null: false
    t.boolean "archived", default: false, null: false
    t.index ["member_id", "engine", "field"], name: "idx_on_member_id_engine_field_d163e4dcb0", unique: true
  end

  create_table "imported_rank_holders", force: :cascade do |t|
    t.bigint "imported_rank_id", null: false
    t.bigint "member_id", null: false
    t.index ["imported_rank_id"], name: "index_imported_rank_holders_on_imported_rank_id"
    t.index ["member_id"], name: "index_imported_rank_holders_on_member_id", unique: true
  end

  create_table "imported_ranks", force: :cascade do |t|
    t.string "source", null: false
    t.integer "original_id", null: false
    t.string "label", null: false
    t.integer "minimum_posts"
    t.integer "stars", default: 0, null: false
    t.string "image", default: "", null: false
    t.bigint "rank_id"
    t.index ["rank_id"], name: "index_imported_ranks_on_rank_id", unique: true
    t.index ["source", "original_id"], name: "index_imported_ranks_on_source_and_original_id", unique: true
  end

  create_table "imported_reason_records", force: :cascade do |t|
    t.string "source", null: false
    t.string "engine", null: false
    t.string "catalog", null: false
    t.string "kind", null: false
    t.bigint "origin_id", null: false
    t.text "fields", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["catalog", "source", "kind", "origin_id"], name: "index_imported_reason_on_identity", unique: true
    t.index ["source"], name: "index_imported_reason_records_on_source"
    t.check_constraint "origin_id >= 0 AND (kind::text = 'reason'::text AND (engine::text = ANY (ARRAY['mybb18'::character varying::text, 'rubyboard'::character varying::text])) OR (kind::text = ANY (ARRAY['reason'::character varying::text, 'description'::character varying::text])) AND (engine::text = ANY (ARRAY['phpbb30'::character varying::text, 'phpbb31'::character varying::text, 'phpbb32'::character varying::text, 'phpbb33'::character varying::text])))", name: "imported_reason_valid_key"
  end

  create_table "imported_recipients", force: :cascade do |t|
    t.bigint "imported_message_id", null: false
    t.bigint "member_id", null: false
    t.boolean "blind", null: false
    t.boolean "kept", null: false
    t.boolean "opened", null: false
    t.boolean "via_group", default: false, null: false
    t.boolean "replied", default: false, null: false
    t.boolean "forwarded", default: false, null: false
    t.boolean "forwarded_message", default: false, null: false
    t.boolean "inbox", default: true, null: false
    t.datetime "opened_at"
    t.text "copy_state"
    t.index ["imported_message_id", "member_id"], name: "index_imported_recipients_on_imported_message_id_and_member_id", unique: true
    t.index ["member_id", "kept", "opened", "imported_message_id"], name: "index_imported_mailbox"
    t.index ["member_id"], name: "index_imported_recipients_on_member_id"
    t.check_constraint "opened_at IS NULL OR kept AND opened", name: "imported_recipient_opened_at"
  end

  create_table "imported_site_settings", force: :cascade do |t|
    t.string "source", null: false
    t.string "engine", null: false
    t.text "fields", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["source"], name: "index_imported_site_settings_on_source", unique: true
  end

  create_table "imported_smiley_records", force: :cascade do |t|
    t.string "source", null: false
    t.string "engine", null: false
    t.string "catalog", null: false
    t.string "kind", null: false
    t.integer "origin_id", null: false
    t.text "fields", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["catalog", "source", "kind", "origin_id"], name: "index_imported_smiley_on_identity", unique: true
    t.index ["source"], name: "index_imported_smiley_records_on_source"
    t.check_constraint "origin_id >= 1 AND origin_id <= 200000 AND ((engine::text = ANY (ARRAY['smf20'::character varying::text, 'smf21'::character varying::text])) AND (kind::text = ANY (ARRAY['definition'::character varying::text, 'setting'::character varying::text])) OR engine::text = 'smf21'::text AND kind::text = 'mapping'::text)", name: "imported_smiley_valid_key"
  end

  create_table "invitation_codes", force: :cascade do |t|
    t.bigint "inviter_id", null: false
    t.string "code_digest", null: false
    t.datetime "expires_at", null: false
    t.datetime "created_at", null: false
    t.index ["code_digest"], name: "index_invitation_codes_on_code_digest", unique: true
    t.index ["expires_at"], name: "index_invitation_codes_on_expires_at"
    t.index ["inviter_id"], name: "index_invitation_codes_on_inviter_id"
  end

  create_table "invitations", force: :cascade do |t|
    t.string "email", null: false
    t.string "token_digest", null: false
    t.bigint "inviter_id"
    t.datetime "expires_at", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["email"], name: "invite_per_email", unique: true, where: "(inviter_id IS NOT NULL)"
    t.index ["email"], name: "signup_per_email", unique: true, where: "(inviter_id IS NULL)"
    t.index ["expires_at"], name: "index_invitations_on_expires_at"
    t.index ["inviter_id"], name: "index_invitations_on_inviter_id"
    t.index ["token_digest"], name: "index_invitations_on_token_digest", unique: true
  end

  create_table "legacy_aliases", force: :cascade do |t|
    t.string "batch", null: false
    t.string "source", null: false
    t.string "kind", null: false
    t.integer "original_id", null: false
    t.integer "local_id", null: false
    t.index ["batch"], name: "index_legacy_aliases_on_batch"
    t.index ["source", "kind", "original_id"], name: "index_legacy_aliases_on_source_and_kind_and_original_id", unique: true
  end

  create_table "mail_budgets", primary_key: "month", id: :string, force: :cascade do |t|
    t.integer "attempts", default: 0, null: false
  end

  create_table "mail_thread_links", force: :cascade do |t|
    t.bigint "child_private_message_id"
    t.bigint "child_imported_message_id"
    t.bigint "root_private_message_id"
    t.bigint "root_imported_message_id"
    t.index ["child_imported_message_id"], name: "index_mail_thread_links_on_child_imported_message_id", unique: true
    t.index ["child_private_message_id"], name: "index_mail_thread_links_on_child_private_message_id", unique: true
    t.index ["root_imported_message_id"], name: "index_mail_thread_links_on_root_imported_message_id"
    t.index ["root_private_message_id"], name: "index_mail_thread_links_on_root_private_message_id"
    t.check_constraint "(child_private_message_id IS NULL) <> (child_imported_message_id IS NULL)", name: "one_mail_thread_child"
    t.check_constraint "(root_private_message_id IS NULL) <> (root_imported_message_id IS NULL)", name: "one_mail_thread_root"
    t.check_constraint "child_imported_message_id IS NULL OR root_imported_message_id IS NULL OR child_imported_message_id <> root_imported_message_id", name: "distinct_imported_mail_thread"
    t.check_constraint "child_private_message_id IS NULL OR root_private_message_id IS NULL OR child_private_message_id <> root_private_message_id", name: "distinct_private_mail_thread"
  end

  create_table "member_contacts", force: :cascade do |t|
    t.bigint "member_id", null: false
    t.bigint "peer_id", null: false
    t.datetime "created_at"
    t.datetime "updated_at", null: false
    t.index ["member_id", "peer_id"], name: "index_member_contacts_on_member_id_and_peer_id", unique: true
    t.index ["peer_id"], name: "index_member_contacts_on_peer_id"
    t.check_constraint "member_id <> peer_id", name: "member_contact_not_self"
  end

  create_table "member_ignores", force: :cascade do |t|
    t.bigint "member_id", null: false
    t.bigint "ignored_id", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["ignored_id"], name: "index_member_ignores_on_ignored_id"
    t.index ["member_id", "ignored_id"], name: "index_member_ignores_on_member_id_and_ignored_id", unique: true
    t.check_constraint "member_id <> ignored_id", name: "member_ignore_pair"
  end

  create_table "member_notes", force: :cascade do |t|
    t.bigint "member_id", null: false
    t.string "source", limit: 40
    t.string "kind", null: false
    t.text "body", null: false
    t.string "engine", null: false
    t.string "origin", null: false
    t.bigint "original_id", null: false
    t.integer "lock_version", default: 0, null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["member_id", "kind"], name: "index_member_notes_on_member_id_and_kind", unique: true
    t.index ["member_id"], name: "index_member_notes_on_member_id"
    t.index ["origin", "kind", "original_id"], name: "index_member_notes_on_origin_and_kind_and_original_id", unique: true
    t.index ["source"], name: "index_member_notes_on_source"
    t.check_constraint "kind::text = ANY (ARRAY['member_notepad'::character varying::text, 'member_staff_note'::character varying::text])", name: "member_note_audience"
  end

  create_table "members", force: :cascade do |t|
    t.string "name", null: false
    t.string "avatar", default: "fox", null: false
    t.string "signature"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.string "email"
    t.string "password_digest"
    t.datetime "verified_at"
    t.datetime "suspended_at"
    t.string "role", default: "member", null: false
    t.string "time_zone", default: "UTC", null: false
    t.string "reset_nonce"
    t.string "pending_challenge_digest"
    t.text "otp_secret"
    t.bigint "last_otp_at"
    t.json "otp_recovery_digests", default: [], null: false
    t.string "email_less_status"
    t.bigint "rank_id"
    t.datetime "suspended_until"
    t.string "avatar_version", limit: 24
    t.string "theme", default: "classic", null: false
    t.string "locale", default: "en", null: false
    t.boolean "show_online", default: false, null: false
    t.json "password_recovery_digests", default: [], null: false
    t.datetime "closed_at"
    t.boolean "receive_private_messages", default: true, null: false
    t.boolean "alert_on_mention", default: true, null: false
    t.boolean "alert_on_reply", default: true, null: false
    t.boolean "alert_on_new_topic", default: true, null: false
    t.boolean "show_images", default: true, null: false
    t.boolean "show_videos", default: true, null: false
    t.boolean "show_signatures", default: true, null: false
    t.boolean "show_avatars", default: true, null: false
    t.index "lower((email)::text)", name: "unique_member_email", unique: true
    t.index "lower((name)::text)", name: "unique_member_handle", unique: true
    t.index ["id"], name: "pending_registrations", where: "((email_less_status)::text = 'pending'::text)"
    t.index ["name"], name: "index_members_on_name", unique: true
    t.index ["rank_id"], name: "index_members_on_rank_id"
  end

  create_table "memberships", force: :cascade do |t|
    t.bigint "group_id", null: false
    t.bigint "member_id", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["group_id", "member_id"], name: "index_memberships_on_group_id_and_member_id", unique: true
    t.index ["member_id"], name: "index_memberships_on_member_id"
  end

  create_table "message_blocks", force: :cascade do |t|
    t.bigint "member_id", null: false
    t.bigint "blocked_id", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["blocked_id"], name: "index_message_blocks_on_blocked_id"
    t.index ["member_id", "blocked_id"], name: "index_message_blocks_on_member_id_and_blocked_id", unique: true
    t.check_constraint "member_id <> blocked_id", name: "private_block_pair"
  end

  create_table "message_report_conflicts", force: :cascade do |t|
    t.bigint "message_report_id", null: false
    t.bigint "member_id", null: false
    t.index ["member_id", "message_report_id"], name: "idx_on_member_id_message_report_id_8e2485475a", unique: true
    t.index ["message_report_id"], name: "index_message_report_conflicts_on_message_report_id"
  end

  create_table "message_reports", force: :cascade do |t|
    t.integer "private_message_id"
    t.bigint "author_id", null: false
    t.bigint "reporter_id", null: false
    t.datetime "sent_at", null: false
    t.text "body", null: false
    t.string "category", null: false
    t.bigint "reviewer_id"
    t.string "outcome"
    t.datetime "resolved_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.integer "imported_recipient_id"
    t.index ["author_id"], name: "index_message_reports_on_author_id"
    t.index ["created_at"], name: "index_message_reports_on_created_at"
    t.index ["imported_recipient_id"], name: "index_message_reports_on_imported_recipient_id", unique: true
    t.index ["private_message_id"], name: "index_message_reports_on_private_message_id", unique: true
    t.index ["reporter_id"], name: "index_message_reports_on_reporter_id"
    t.index ["reviewer_id"], name: "index_message_reports_on_reviewer_id"
    t.check_constraint "(private_message_id IS NULL) <> (imported_recipient_id IS NULL)", name: "one_reported_message_copy"
    t.check_constraint "author_id <> reporter_id", name: "message_report_pair"
    t.check_constraint "outcome::text = ANY (ARRAY['handled'::character varying::text, 'dismissed'::character varying::text])", name: "message_review_outcome"
    t.check_constraint "reviewer_id <> author_id AND reviewer_id <> reporter_id", name: "independent_message_reviewer"
  end

  create_table "moderation_events", force: :cascade do |t|
    t.bigint "actor_id", null: false
    t.bigint "forum_id", null: false
    t.bigint "related_forum_id"
    t.string "action", null: false
    t.string "target_type", null: false
    t.integer "target_id", null: false
    t.text "reason", null: false
    t.datetime "created_at", null: false
    t.index ["actor_id"], name: "index_moderation_events_on_actor_id"
    t.index ["forum_id"], name: "index_moderation_events_on_forum_id"
    t.index ["related_forum_id"], name: "index_moderation_events_on_related_forum_id"
    t.index ["target_type", "target_id"], name: "index_moderation_events_on_target_type_and_target_id"
  end

  create_table "move_checkpoints", force: :cascade do |t|
    t.string "source", null: false
    t.string "approval", null: false
    t.integer "processed", default: 0, null: false
    t.integer "renamed", default: 0, null: false
    t.bigint "category_id", null: false
    t.bigint "forum_id"
    t.bigint "topic_id"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["category_id"], name: "index_move_checkpoints_on_category_id"
    t.index ["forum_id"], name: "index_move_checkpoints_on_forum_id"
    t.index ["source"], name: "index_move_checkpoints_on_source", unique: true
    t.index ["topic_id"], name: "index_move_checkpoints_on_topic_id"
  end

  create_table "move_receipts", force: :cascade do |t|
    t.string "source", null: false
    t.string "engine", null: false
    t.string "checksum", null: false
    t.json "table_counts", null: false
    t.json "packaged", null: false
    t.integer "renamed", null: false
    t.integer "exceptions", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.json "outcomes", default: {}, null: false
    t.index ["source"], name: "index_move_receipts_on_source", unique: true
  end

  create_table "owner_setups", force: :cascade do |t|
    t.string "token_digest", null: false
    t.datetime "expires_at", null: false
  end

  create_table "poll_votes", force: :cascade do |t|
    t.bigint "poll_id", null: false
    t.bigint "member_id", null: false
    t.integer "choice", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["member_id"], name: "index_poll_votes_on_member_id"
    t.index ["poll_id", "member_id"], name: "index_poll_votes_on_poll_id_and_member_id", unique: true
    t.check_constraint "choice >= 1 AND choice <= 10", name: "poll_choice_range"
  end

  create_table "polls", force: :cascade do |t|
    t.bigint "topic_id", null: false
    t.bigint "member_id", null: false
    t.string "question", null: false
    t.json "options", null: false
    t.integer "days"
    t.datetime "closed_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.json "historical_counts"
    t.integer "historical_guest_voters"
    t.integer "historical_max_choices"
    t.index ["member_id"], name: "index_polls_on_member_id"
    t.index ["topic_id"], name: "index_polls_on_topic_id", unique: true
  end

  create_table "post_attachments", force: :cascade do |t|
    t.bigint "post_id", null: false
    t.string "name", null: false
    t.integer "byte_size", null: false
    t.string "sha256", null: false
    t.binary "payload", null: false
    t.datetime "released_at"
    t.integer "lock_version", default: 0, null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.bigint "download_count", default: 0, null: false
    t.text "source_file"
    t.index ["post_id"], name: "index_post_attachments_on_post_id"
    t.index ["released_at", "id"], name: "index_post_attachments_on_released_at_and_id"
  end

  create_table "post_citations", force: :cascade do |t|
    t.bigint "post_id", null: false
    t.bigint "quoted_post_id", null: false
    t.integer "byte_offset", null: false
    t.string "body_sha256", limit: 64, null: false
    t.index ["post_id", "byte_offset"], name: "index_post_citations_on_post_id_and_byte_offset", unique: true
    t.index ["quoted_post_id"], name: "index_post_citations_on_quoted_post_id"
    t.check_constraint "byte_offset >= 0", name: "citation_nonnegative_offset"
    t.check_constraint "length(body_sha256::text) = 64", name: "citation_digest_length"
  end

  create_table "post_images", force: :cascade do |t|
    t.bigint "post_id", null: false
    t.bigint "member_id", null: false
    t.string "alt_text", limit: 250, null: false
    t.binary "jpeg", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.bigint "download_count", default: 0, null: false
    t.text "source_file"
    t.bigint "draft_photo_id"
    t.index ["member_id"], name: "index_post_images_on_member_id"
    t.index ["post_id"], name: "index_post_images_on_post_id"
    t.check_constraint "length(alt_text::text) >= 1 AND length(alt_text::text) <= 250", name: "post_image_description"
    t.check_constraint "length(jpeg) > 0", name: "post_image_binary"
  end

  create_table "post_redirects", primary_key: "post_id", id: :serial, force: :cascade do |t|
    t.bigint "topic_id", null: false
    t.index ["topic_id"], name: "index_post_redirects_on_topic_id"
  end

  create_table "post_reviews", force: :cascade do |t|
    t.bigint "forum_id", null: false
    t.bigint "member_id", null: false
    t.bigint "reviewer_id"
    t.integer "topic_id"
    t.integer "post_id"
    t.string "submission_key", null: false
    t.text "payload"
    t.string "decision"
    t.text "reason"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.string "spam_signal"
    t.index ["forum_id"], name: "index_post_reviews_on_forum_id"
    t.index ["member_id", "submission_key"], name: "index_post_reviews_on_member_id_and_submission_key", unique: true
    t.index ["member_id"], name: "index_post_reviews_on_member_id"
    t.index ["member_id"], name: "one_pending_first_post", unique: true, where: "(decision IS NULL)"
    t.index ["reviewer_id"], name: "index_post_reviews_on_reviewer_id"
    t.index ["topic_id"], name: "index_post_reviews_on_topic_id"
    t.check_constraint "decision IS NULL OR (decision::text = ANY (ARRAY['approved'::character varying::text, 'declined'::character varying::text, 'withdrawn'::character varying::text]))", name: "valid_review_decision"
  end

  create_table "post_revisions", force: :cascade do |t|
    t.bigint "post_id", null: false
    t.text "body", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.string "markup", default: "plain", null: false
    t.bigint "editor_id"
    t.index ["editor_id"], name: "index_post_revisions_on_editor_id"
    t.index ["post_id"], name: "index_post_revisions_on_post_id"
  end

  create_table "post_search_index", primary_key: "post_id", id: :bigint, default: nil, force: :cascade do |t|
    t.text "title", null: false
    t.text "body", null: false
    t.virtual "document", type: :tsvector, as: "to_tsvector('simple'::regconfig, regexp_replace(((title || ' '::text) || body), '[[:space:][:punct:]\\u2000-\\u206f]+'::text, ' '::text, 'g'::text))", stored: true
    t.index "to_tsvector('simple'::regconfig, regexp_replace(body, '[[:space:][:punct:]\\u2000-\\u206f]+'::text, ' '::text, 'g'::text))", name: "index_post_search_text", using: :gin
    t.index ["document"], name: "post_search_document", using: :gin
  end

  create_table "post_thanks", force: :cascade do |t|
    t.bigint "post_id", null: false
    t.bigint "member_id", null: false
    t.datetime "created_at", null: false
    t.index ["member_id"], name: "index_post_thanks_on_member_id"
    t.index ["post_id", "member_id"], name: "index_post_thanks_on_post_id_and_member_id", unique: true
  end

  create_table "posts", force: :cascade do |t|
    t.bigint "topic_id", null: false
    t.bigint "member_id", null: false
    t.text "body", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.integer "revision_number", default: 0, null: false
    t.string "markup", default: "plain", null: false
    t.datetime "removed_at"
    t.bigint "removal_event_id"
    t.datetime "last_edited_at"
    t.string "subject", limit: 255
    t.boolean "edit_locked", default: false, null: false
    t.boolean "counted", default: true, null: false
    t.boolean "show_signature", default: true, null: false
    t.bigint "reply_to_id"
    t.boolean "smileys_enabled", default: true, null: false
    t.boolean "auto_links_enabled", default: true, null: false
    t.text "render_source"
    t.index ["member_id"], name: "index_posts_on_member_id"
    t.index ["removal_event_id"], name: "index_posts_on_removal_event_id"
    t.index ["reply_to_id"], name: "index_posts_on_reply_to_id"
    t.index ["topic_id", "id"], name: "index_posts_on_topic_id_and_id"
    t.index ["topic_id"], name: "hidden_posts_by_topic", where: "(removed_at IS NOT NULL)"
    t.index ["topic_id"], name: "index_posts_on_topic_id"
  end

  create_table "private_messages", force: :cascade do |t|
    t.bigint "sender_id", null: false
    t.bigint "recipient_id", null: false
    t.text "body", null: false
    t.string "submission_key", null: false
    t.datetime "read_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.text "subject"
    t.datetime "imported_until"
    t.boolean "read_time_unknown", default: false, null: false
    t.datetime "sender_removed_at"
    t.datetime "recipient_removed_at"
    t.text "source_details"
    t.index ["created_at"], name: "index_private_messages_on_created_at"
    t.index ["imported_until"], name: "index_private_messages_on_imported_until", where: "(imported_until IS NOT NULL)"
    t.index ["recipient_id", "read_at", "created_at"], name: "idx_on_recipient_id_read_at_created_at_3f939c5dc2"
    t.index ["sender_id", "created_at"], name: "index_private_messages_on_sender_id_and_created_at"
    t.index ["sender_id", "recipient_id", "created_at"], name: "idx_on_sender_id_recipient_id_created_at_6d75b113d9"
    t.index ["sender_id", "submission_key"], name: "index_private_messages_on_sender_id_and_submission_key", unique: true
    t.check_constraint "sender_id <> recipient_id", name: "private_message_pair"
  end

  create_table "profile_fields", force: :cascade do |t|
    t.string "name", null: false
    t.string "hint", default: "", null: false
    t.string "audience", default: "members", null: false
    t.boolean "in_posts", default: false, null: false
    t.integer "lock_version", default: 0, null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index "lower((name)::text)", name: "unique_profile_field_name", unique: true
    t.index ["in_posts"], name: "one_post_profile_field", unique: true, where: "in_posts"
    t.check_constraint "audience::text = ANY (ARRAY['members'::character varying::text, 'public'::character varying::text])", name: "valid_field_audience"
  end

  create_table "profile_values", force: :cascade do |t|
    t.bigint "profile_field_id", null: false
    t.bigint "member_id", null: false
    t.text "body", null: false
    t.string "audience", default: "members", null: false
    t.boolean "in_posts", default: false, null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["member_id", "profile_field_id"], name: "index_profile_values_on_member_id_and_profile_field_id", unique: true
    t.index ["profile_field_id"], name: "index_profile_values_on_profile_field_id"
    t.check_constraint "NOT in_posts OR audience::text <> 'private'::text", name: "private_fields_off_posts"
    t.check_constraint "audience::text = ANY (ARRAY['private'::character varying::text, 'members'::character varying::text, 'public'::character varying::text])", name: "valid_profile_audience"
  end

  create_table "ranks", force: :cascade do |t|
    t.string "name", null: false
    t.integer "minimum_posts"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index "lower((name)::text)", name: "unique_rank_name", unique: true
    t.index ["minimum_posts"], name: "index_ranks_on_minimum_posts", unique: true
    t.check_constraint "minimum_posts IS NULL OR minimum_posts >= 0 AND minimum_posts <= 1000000", name: "valid_rank_threshold"
  end

  create_table "read_marks", force: :cascade do |t|
    t.bigint "topic_id", null: false
    t.bigint "member_id", null: false
    t.integer "post_id", null: false
    t.integer "revision", default: 0, null: false
    t.index ["member_id", "topic_id"], name: "index_read_marks_on_member_id_and_topic_id", unique: true
    t.index ["member_id"], name: "index_read_marks_on_member_id"
    t.index ["topic_id"], name: "index_read_marks_on_topic_id"
  end

  create_table "registration_answers", force: :cascade do |t|
    t.bigint "member_id", null: false
    t.string "question", null: false
    t.text "body", null: false
    t.index ["member_id"], name: "index_registration_answers_on_member_id", unique: true
  end

  create_table "registration_counts", primary_key: "day", id: :date, force: :cascade do |t|
    t.integer "registrations", default: 0, null: false
  end

  create_table "registration_settings", force: :cascade do |t|
    t.string "mode", null: false
    t.integer "daily_limit", default: 0, null: false
    t.string "approval_question", default: "", null: false
    t.check_constraint "daily_limit >= 0", name: "nonnegative_daily_registration_limit"
    t.check_constraint "id = 1", name: "one_board_policy"
  end

  create_table "report_appeals", force: :cascade do |t|
    t.bigint "report_id", null: false
    t.text "statement", null: false
    t.bigint "reviewer_id"
    t.string "outcome"
    t.text "review_reason"
    t.datetime "reviewed_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["report_id"], name: "index_report_appeals_on_report_id", unique: true
    t.index ["reviewer_id"], name: "index_report_appeals_on_reviewer_id"
    t.check_constraint "outcome::text = ANY (ARRAY['upheld'::character varying::text, 'overturned'::character varying::text])", name: "appeal_outcome"
  end

  create_table "report_events", force: :cascade do |t|
    t.bigint "report_id", null: false
    t.bigint "actor_id", null: false
    t.string "kind", null: false
    t.text "staff_note"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["actor_id"], name: "index_report_events_on_actor_id"
    t.index ["report_id"], name: "index_report_events_on_report_id"
  end

  create_table "report_evidences", force: :cascade do |t|
    t.bigint "report_id", null: false
    t.text "body", null: false
    t.text "title", null: false
    t.integer "revision", null: false
    t.datetime "expires_at", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["expires_at"], name: "index_report_evidences_on_expires_at"
    t.index ["report_id"], name: "index_report_evidences_on_report_id", unique: true
  end

  create_table "report_reasons", force: :cascade do |t|
    t.string "label", limit: 100, null: false
    t.string "label_key", null: false
    t.boolean "require_details", default: false, null: false
    t.integer "position", default: 0, null: false
    t.boolean "enabled", default: false, null: false
    t.integer "lock_version", default: 0, null: false
    t.bigint "imported_reason_record_id"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["imported_reason_record_id"], name: "index_report_reasons_on_imported_reason_record_id", unique: true
    t.index ["label_key"], name: "index_report_reasons_on_label_key", unique: true
    t.check_constraint "\"position\" >= 0 AND \"position\" <= 65535", name: "report_reason_position"
    t.check_constraint "length(label::text) >= 1 AND length(label::text) <= 100", name: "report_reason_label_length"
  end

  create_table "report_resolutions", force: :cascade do |t|
    t.bigint "report_id", null: false
    t.bigint "resolver_id", null: false
    t.string "disposition", null: false
    t.text "reason", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["report_id"], name: "index_report_resolutions_on_report_id", unique: true
    t.index ["resolver_id"], name: "index_report_resolutions_on_resolver_id"
    t.check_constraint "disposition::text = ANY (ARRAY['warning'::character varying::text, 'handled'::character varying::text, 'dismissed'::character varying::text])", name: "report_disposition"
  end

  create_table "reports", force: :cascade do |t|
    t.integer "post_id", null: false
    t.bigint "forum_id", null: false
    t.bigint "reporter_id", null: false
    t.bigint "author_id", null: false
    t.bigint "assignee_id"
    t.string "category", null: false
    t.text "details"
    t.datetime "resolved_at"
    t.datetime "warning_read_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.string "reason_label", limit: 100
    t.boolean "reason_requires_details", default: false, null: false
    t.index ["assignee_id"], name: "index_reports_on_assignee_id"
    t.index ["author_id"], name: "index_reports_on_author_id"
    t.index ["forum_id"], name: "index_reports_on_forum_id"
    t.index ["post_id", "reporter_id", "forum_id"], name: "unique_open_post_report_in_forum", unique: true, where: "(resolved_at IS NULL)"
    t.index ["post_id"], name: "index_reports_on_post_id"
    t.index ["reporter_id"], name: "index_reports_on_reporter_id"
    t.check_constraint "assignee_id <> author_id AND assignee_id <> reporter_id", name: "independent_assignee"
    t.check_constraint "author_id <> reporter_id", name: "cannot_report_self"
  end

  create_table "sanctions", force: :cascade do |t|
    t.bigint "member_id", null: false
    t.bigint "actor_id", null: false
    t.string "kind", null: false
    t.text "reason", null: false
    t.datetime "expires_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["actor_id"], name: "index_sanctions_on_actor_id"
    t.index ["member_id", "id"], name: "index_sanctions_on_member_id_and_id"
    t.check_constraint "kind::text = 'suspend'::text AND expires_at IS NOT NULL OR (kind::text = ANY (ARRAY['ban'::character varying::text, 'lift'::character varying::text])) AND expires_at IS NULL", name: "valid_sanction_kind"
  end

  create_table "saved_posts", force: :cascade do |t|
    t.bigint "member_id", null: false
    t.bigint "post_id", null: false
    t.datetime "created_at", null: false
    t.index ["member_id", "id"], name: "index_saved_posts_on_member_id_and_id"
    t.index ["member_id", "post_id"], name: "index_saved_posts_on_member_id_and_post_id", unique: true
    t.index ["post_id"], name: "index_saved_posts_on_post_id"
  end

  create_table "saved_searches", force: :cascade do |t|
    t.bigint "member_id", null: false
    t.bigint "forum_id"
    t.text "name", null: false
    t.text "criteria", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["forum_id"], name: "index_saved_searches_on_forum_id"
    t.index ["member_id"], name: "index_saved_searches_on_member_id"
  end

  create_table "sessions", force: :cascade do |t|
    t.bigint "member_id", null: false
    t.string "token_digest", null: false
    t.string "user_agent", null: false
    t.datetime "last_seen_at", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["last_seen_at"], name: "index_sessions_on_last_seen_at"
    t.index ["member_id"], name: "index_sessions_on_member_id"
    t.index ["token_digest"], name: "index_sessions_on_token_digest", unique: true
  end

  create_table "spam_activities", id: false, force: :cascade do |t|
    t.date "day", null: false
    t.string "surface", null: false
    t.string "signal", null: false
    t.integer "total", default: 1, null: false
    t.index ["day", "surface", "signal"], name: "spam_activity_by_day", unique: true
  end

  create_table "spam_cleanup_batches", force: :cascade do |t|
    t.bigint "actor_id", null: false
    t.bigint "member_id", null: false
    t.bigint "undone_by_id"
    t.datetime "undone_at"
    t.datetime "created_at", null: false
    t.index ["actor_id"], name: "index_spam_cleanup_batches_on_actor_id"
    t.index ["member_id"], name: "index_spam_cleanup_batches_on_member_id"
    t.index ["undone_by_id"], name: "index_spam_cleanup_batches_on_undone_by_id"
  end

  create_table "spam_cleanup_items", force: :cascade do |t|
    t.bigint "spam_cleanup_batch_id", null: false
    t.bigint "moderation_event_id", null: false
    t.index ["moderation_event_id"], name: "index_spam_cleanup_items_on_moderation_event_id", unique: true
    t.index ["spam_cleanup_batch_id"], name: "index_spam_cleanup_items_on_spam_cleanup_batch_id"
  end

  create_table "spam_rule_edits", force: :cascade do |t|
    t.bigint "spam_rule_id", null: false
    t.bigint "editor_id"
    t.text "literal", null: false
    t.boolean "enabled", null: false
    t.datetime "created_at", null: false
    t.index ["editor_id"], name: "index_spam_rule_edits_on_editor_id"
    t.index ["spam_rule_id"], name: "index_spam_rule_edits_on_spam_rule_id"
  end

  create_table "spam_rules", force: :cascade do |t|
    t.bigint "imported_history_id", null: false
    t.string "kind", null: false
    t.text "literal", null: false
    t.text "folded", null: false
    t.boolean "enabled", default: false, null: false
    t.integer "lock_version", default: 0, null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["imported_history_id"], name: "index_spam_rules_on_imported_history_id", unique: true
    t.index ["kind", "enabled"], name: "index_spam_rules_on_kind_and_enabled"
    t.index ["kind", "folded"], name: "index_spam_rules_on_kind_and_folded", unique: true
    t.check_constraint "kind::text = ANY (ARRAY['name_rule'::character varying::text, 'word_rule'::character varying::text])", name: "local_spam_rule_kind"
  end

  create_table "spam_settings", force: :cascade do |t|
    t.boolean "enabled", default: true, null: false
    t.boolean "signup_honeypot", default: true, null: false
    t.integer "signup_attempts", default: 20, null: false
    t.integer "new_member_days", default: 7, null: false
    t.integer "new_member_posts", default: 3, null: false
    t.integer "new_member_links", default: 2, null: false
    t.boolean "repeat_post_review", default: true, null: false
    t.integer "new_contact_limit", default: 5, null: false
    t.boolean "repeated_messages", default: true, null: false
    t.integer "new_chat_limit", default: 6, null: false
    t.text "email_domains", default: "", null: false
    t.text "domains", default: "", null: false
    t.text "phrases", default: "", null: false
    t.integer "lock_version", default: 0, null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.check_constraint "id = 1", name: "single_spam_settings_row"
  end

  create_table "submissions", force: :cascade do |t|
    t.bigint "member_id", null: false
    t.string "submission_key", null: false
    t.string "destination_type", null: false
    t.bigint "destination_id", null: false
    t.integer "post_id"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.integer "source_forum_id"
    t.string "body_digest"
    t.index ["destination_type", "destination_id"], name: "index_submissions_on_destination"
    t.index ["member_id", "created_at"], name: "index_submissions_on_member_id_and_created_at"
    t.index ["member_id", "source_forum_id", "created_at"], name: "recent_forum_submissions"
    t.index ["member_id", "submission_key"], name: "index_submissions_on_member_id_and_submission_key", unique: true
    t.index ["member_id"], name: "index_submissions_on_member_id"
  end

  create_table "theme_images", force: :cascade do |t|
    t.bigint "board_extension_id", null: false
    t.string "slot", null: false
    t.binary "data", null: false
    t.string "digest", null: false
    t.index ["board_extension_id", "slot"], name: "index_theme_images_on_board_extension_id_and_slot", unique: true
  end

  create_table "theme_template_versions", force: :cascade do |t|
    t.bigint "board_extension_id", null: false
    t.string "part", limit: 25, null: false
    t.text "source", null: false
    t.datetime "created_at", null: false
    t.index ["board_extension_id", "part", "id"], name: "idx_on_board_extension_id_part_id_bb34175528"
  end

  create_table "topic_follows", force: :cascade do |t|
    t.bigint "member_id", null: false
    t.bigint "topic_id", null: false
    t.string "kind", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.bigint "bookmark_post_id"
    t.index ["bookmark_post_id"], name: "index_topic_follows_on_bookmark_post_id"
    t.index ["member_id", "kind", "topic_id"], name: "index_topic_follows_on_member_id_and_kind_and_topic_id", unique: true
    t.index ["topic_id"], name: "index_topic_follows_on_topic_id"
    t.check_constraint "kind::text = ANY (ARRAY['subscription'::character varying::text, 'bookmark'::character varying::text])"
  end

  create_table "topic_labels", force: :cascade do |t|
    t.bigint "topic_id", null: false
    t.bigint "topic_prefix_id", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["topic_id"], name: "index_topic_labels_on_topic_id", unique: true
    t.index ["topic_prefix_id"], name: "index_topic_labels_on_topic_prefix_id"
  end

  create_table "topic_prefixes", force: :cascade do |t|
    t.bigint "forum_id", null: false
    t.string "name", limit: 24, null: false
    t.string "tone", default: "blue", null: false
    t.integer "position", default: 10, null: false
    t.boolean "staff_only", default: false, null: false
    t.boolean "retired", default: false, null: false
    t.integer "lock_version", default: 0, null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index "forum_id, lower((name)::text)", name: "prefix_name_per_forum", unique: true
    t.index ["forum_id"], name: "index_topic_prefixes_on_forum_id"
  end

  create_table "topic_redirects", primary_key: "old_id", force: :cascade do |t|
    t.bigint "topic_id", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["topic_id"], name: "index_topic_redirects_on_topic_id"
  end

  create_table "topics", force: :cascade do |t|
    t.bigint "forum_id", null: false
    t.string "title", null: false
    t.boolean "pinned", default: false, null: false
    t.boolean "locked", default: false, null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.boolean "board_pin", default: false, null: false
    t.bigint "view_count", default: 0, null: false
    t.index ["forum_id"], name: "index_topics_on_forum_id"
  end

  add_foreign_key "addon_links", "board_extensions", on_delete: :cascade
  add_foreign_key "addon_links", "forums", on_delete: :cascade
  add_foreign_key "addon_links", "posts", on_delete: :cascade
  add_foreign_key "addon_links", "topics", on_delete: :cascade
  add_foreign_key "alert_mails", "members", on_delete: :cascade
  add_foreign_key "alerts", "members", on_delete: :cascade
  add_foreign_key "alerts", "posts", on_delete: :cascade
  add_foreign_key "archive_identities", "members"
  add_foreign_key "archive_identities", "members", column: "reviewer_id"
  add_foreign_key "avatars", "members", on_delete: :cascade
  add_foreign_key "board_extensions", "board_extensions", column: "template_parent_id", name: "board_extensions_template_parent_id_fkey"
  add_foreign_key "chat_lines", "board_extensions", on_delete: :cascade
  add_foreign_key "chat_lines", "members"
  add_foreign_key "conversation_archives", "members", column: "peer_id", on_delete: :cascade
  add_foreign_key "conversation_archives", "members", on_delete: :cascade
  add_foreign_key "conversation_ignores", "members", column: "peer_id", on_delete: :cascade
  add_foreign_key "conversation_ignores", "members", on_delete: :cascade
  add_foreign_key "draft_files", "drafts", on_delete: :cascade
  add_foreign_key "draft_photos", "drafts", on_delete: :cascade
  add_foreign_key "draft_photos", "post_reviews", on_delete: :cascade
  add_foreign_key "drafts", "members"
  add_foreign_key "forum_artwork_links", "forum_artworks", on_delete: :cascade
  add_foreign_key "forum_artwork_links", "posts", on_delete: :cascade
  add_foreign_key "forum_artwork_links", "topics", on_delete: :cascade
  add_foreign_key "forum_artwork_variants", "forum_artworks", on_delete: :cascade
  add_foreign_key "forum_artworks", "forums", on_delete: :cascade
  add_foreign_key "forum_bans", "forums", on_delete: :cascade
  add_foreign_key "forum_bans", "members", on_delete: :cascade
  add_foreign_key "forum_bans", "moderation_events"
  add_foreign_key "forum_grants", "forums", on_delete: :cascade
  add_foreign_key "forum_grants", "groups", on_delete: :cascade
  add_foreign_key "forum_mutes", "forums", on_delete: :cascade
  add_foreign_key "forum_mutes", "members", on_delete: :cascade
  add_foreign_key "forum_rules", "forums", on_delete: :cascade
  add_foreign_key "forum_watches", "forums", on_delete: :cascade
  add_foreign_key "forum_watches", "members", on_delete: :cascade
  add_foreign_key "forums", "categories"
  add_foreign_key "forums", "forums", column: "parent_id"
  add_foreign_key "historical_poll_votes", "members"
  add_foreign_key "historical_poll_votes", "polls", on_delete: :cascade
  add_foreign_key "historical_post_edits", "members", column: "editor_id"
  add_foreign_key "historical_post_edits", "posts"
  add_foreign_key "historical_report_reopenings", "imported_histories", on_delete: :nullify
  add_foreign_key "historical_report_reopenings", "members", column: "reopened_by_id", on_delete: :nullify
  add_foreign_key "historical_report_reopenings", "reports", on_delete: :nullify
  add_foreign_key "imported_histories", "forums", on_delete: :nullify
  add_foreign_key "imported_histories", "members", column: "actor_id", on_delete: :nullify
  add_foreign_key "imported_histories", "members", on_delete: :nullify
  add_foreign_key "imported_histories", "posts", on_delete: :nullify
  add_foreign_key "imported_histories", "topics", on_delete: :nullify
  add_foreign_key "imported_image_originals", "avatars", on_delete: :cascade
  add_foreign_key "imported_image_originals", "members", on_delete: :cascade
  add_foreign_key "imported_image_originals", "post_images", on_delete: :cascade
  add_foreign_key "imported_inbox_records", "members", column: "peer_id", on_delete: :cascade
  add_foreign_key "imported_inbox_records", "members", on_delete: :cascade
  add_foreign_key "imported_mail_drafts", "imported_messages", on_delete: :nullify
  add_foreign_key "imported_mail_drafts", "members", on_delete: :cascade
  add_foreign_key "imported_mail_drafts", "private_messages", on_delete: :nullify
  add_foreign_key "imported_mail_files", "imported_messages", on_delete: :cascade
  add_foreign_key "imported_mail_filings", "imported_mail_folders", on_delete: :cascade
  add_foreign_key "imported_mail_filings", "imported_messages", on_delete: :cascade
  add_foreign_key "imported_mail_folders", "members", on_delete: :cascade
  add_foreign_key "imported_mail_groups", "groups", on_delete: :nullify
  add_foreign_key "imported_mail_groups", "imported_messages", on_delete: :cascade
  add_foreign_key "imported_messages", "members", column: "sender_id"
  add_foreign_key "imported_profile_values", "members", on_delete: :cascade
  add_foreign_key "imported_rank_holders", "imported_ranks", on_delete: :cascade
  add_foreign_key "imported_rank_holders", "members", on_delete: :cascade
  add_foreign_key "imported_ranks", "ranks", on_delete: :cascade
  add_foreign_key "imported_recipients", "imported_messages", on_delete: :cascade
  add_foreign_key "imported_recipients", "members"
  add_foreign_key "invitation_codes", "members", column: "inviter_id", on_delete: :cascade
  add_foreign_key "invitations", "members", column: "inviter_id"
  add_foreign_key "mail_thread_links", "imported_messages", column: "child_imported_message_id", on_delete: :cascade
  add_foreign_key "mail_thread_links", "imported_messages", column: "root_imported_message_id", on_delete: :cascade
  add_foreign_key "mail_thread_links", "private_messages", column: "child_private_message_id", on_delete: :cascade
  add_foreign_key "mail_thread_links", "private_messages", column: "root_private_message_id", on_delete: :cascade
  add_foreign_key "member_contacts", "members", column: "peer_id", on_delete: :cascade
  add_foreign_key "member_contacts", "members", on_delete: :cascade
  add_foreign_key "member_ignores", "members", column: "ignored_id", on_delete: :cascade
  add_foreign_key "member_ignores", "members", on_delete: :cascade
  add_foreign_key "member_notes", "members", on_delete: :cascade
  add_foreign_key "members", "ranks", name: "members_rank_id_fkey", on_delete: :nullify
  add_foreign_key "memberships", "groups", on_delete: :cascade
  add_foreign_key "memberships", "members", on_delete: :cascade
  add_foreign_key "message_blocks", "members"
  add_foreign_key "message_blocks", "members", column: "blocked_id"
  add_foreign_key "message_report_conflicts", "members"
  add_foreign_key "message_report_conflicts", "message_reports", on_delete: :cascade
  add_foreign_key "message_reports", "members", column: "author_id"
  add_foreign_key "message_reports", "members", column: "reporter_id"
  add_foreign_key "message_reports", "members", column: "reviewer_id"
  add_foreign_key "moderation_events", "forums"
  add_foreign_key "moderation_events", "forums", column: "related_forum_id"
  add_foreign_key "moderation_events", "members", column: "actor_id"
  add_foreign_key "move_checkpoints", "categories"
  add_foreign_key "move_checkpoints", "forums"
  add_foreign_key "move_checkpoints", "topics"
  add_foreign_key "poll_votes", "members"
  add_foreign_key "poll_votes", "polls", on_delete: :cascade
  add_foreign_key "polls", "members"
  add_foreign_key "polls", "topics", on_delete: :cascade
  add_foreign_key "post_attachments", "posts", on_delete: :cascade
  add_foreign_key "post_citations", "posts", column: "quoted_post_id", on_delete: :cascade
  add_foreign_key "post_citations", "posts", on_delete: :cascade
  add_foreign_key "post_images", "members", on_delete: :cascade
  add_foreign_key "post_images", "posts", on_delete: :cascade
  add_foreign_key "post_redirects", "topics"
  add_foreign_key "post_reviews", "forums"
  add_foreign_key "post_reviews", "members"
  add_foreign_key "post_reviews", "members", column: "reviewer_id"
  add_foreign_key "post_revisions", "members", column: "editor_id"
  add_foreign_key "post_revisions", "posts", on_delete: :cascade
  add_foreign_key "post_thanks", "members", on_delete: :cascade
  add_foreign_key "post_thanks", "posts", on_delete: :cascade
  add_foreign_key "posts", "members"
  add_foreign_key "posts", "moderation_events", column: "removal_event_id", name: "posts_removal_event_id_fkey"
  add_foreign_key "posts", "posts", column: "reply_to_id", name: "posts_reply_to_id_fkey", on_delete: :nullify
  add_foreign_key "posts", "topics"
  add_foreign_key "private_messages", "members", column: "recipient_id"
  add_foreign_key "private_messages", "members", column: "sender_id"
  add_foreign_key "profile_values", "members", on_delete: :cascade
  add_foreign_key "profile_values", "profile_fields", on_delete: :cascade
  add_foreign_key "read_marks", "members"
  add_foreign_key "read_marks", "topics"
  add_foreign_key "registration_answers", "members", on_delete: :cascade
  add_foreign_key "report_appeals", "members", column: "reviewer_id"
  add_foreign_key "report_appeals", "reports", on_delete: :cascade
  add_foreign_key "report_events", "members", column: "actor_id"
  add_foreign_key "report_events", "reports", on_delete: :cascade
  add_foreign_key "report_evidences", "reports", on_delete: :cascade
  add_foreign_key "report_resolutions", "members", column: "resolver_id"
  add_foreign_key "report_resolutions", "reports", on_delete: :cascade
  add_foreign_key "reports", "forums"
  add_foreign_key "reports", "members", column: "assignee_id"
  add_foreign_key "reports", "members", column: "author_id"
  add_foreign_key "reports", "members", column: "reporter_id"
  add_foreign_key "sanctions", "members"
  add_foreign_key "sanctions", "members", column: "actor_id"
  add_foreign_key "saved_posts", "members", on_delete: :cascade
  add_foreign_key "saved_posts", "posts", on_delete: :cascade
  add_foreign_key "saved_searches", "forums", on_delete: :cascade
  add_foreign_key "saved_searches", "members", on_delete: :cascade
  add_foreign_key "sessions", "members"
  add_foreign_key "spam_cleanup_batches", "members"
  add_foreign_key "spam_cleanup_batches", "members", column: "actor_id"
  add_foreign_key "spam_cleanup_batches", "members", column: "undone_by_id"
  add_foreign_key "spam_cleanup_items", "moderation_events"
  add_foreign_key "spam_cleanup_items", "spam_cleanup_batches"
  add_foreign_key "spam_rule_edits", "members", column: "editor_id", on_delete: :nullify
  add_foreign_key "spam_rule_edits", "spam_rules"
  add_foreign_key "spam_rules", "imported_histories"
  add_foreign_key "submissions", "members"
  add_foreign_key "theme_images", "board_extensions", on_delete: :cascade
  add_foreign_key "theme_template_versions", "board_extensions", on_delete: :cascade
  add_foreign_key "topic_follows", "members", on_delete: :cascade
  add_foreign_key "topic_follows", "posts", column: "bookmark_post_id", on_delete: :nullify
  add_foreign_key "topic_follows", "topics", on_delete: :cascade
  add_foreign_key "topic_labels", "topic_prefixes", on_delete: :cascade
  add_foreign_key "topic_labels", "topics", on_delete: :cascade
  add_foreign_key "topic_prefixes", "forums", on_delete: :cascade
  add_foreign_key "topic_redirects", "topics"
  add_foreign_key "topics", "forums"
end
