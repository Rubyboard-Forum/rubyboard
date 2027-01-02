# Rails matches fragments, including nested parameters. Keep moderation
# reports and private mail out of logs alongside credentials.
Rails.application.config.filter_parameters += %i[
  passw token claim_code invitation_code code_digest challenge otp recovery reset_nonce secret _key
  crypt salt certificate ssn cvv cvc email database_url
  body title subject draft_version photo_descriptions quote_ids reply_to_id remove_photos confirmation poll_question poll_options choice
  application_answer profile_details registration_note spam_setting spam_rule spam_sample
  forum_rule staff_note report_details reason appeal_statement statement
  evidence details saved_search package extension_settings club_entries
  artwork avatar_upload image jpeg_data animation_data alt_text payload attachment
  conversation message_text notepad
] + [/\Aq\z/]
