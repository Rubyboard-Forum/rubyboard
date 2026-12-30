Rails.application.configure do
  # Different subkeys keep the account secret separate from cookie encryption.
  keys = Rails.application.key_generator
  config.active_record.encryption.primary_key = keys.generate_key("rubyboard/factors", 32).unpack1("H*")
  config.active_record.encryption.deterministic_key = keys.generate_key("rubyboard/lookup", 32).unpack1("H*")
  config.active_record.encryption.key_derivation_salt = keys.generate_key("rubyboard/salt", 32).unpack1("H*")
  cookie = { "staging" => "__Host-rubyboard_stage", "production" => "__Host-rubyboard" }.fetch(Rails.env, "_rubyboard_session")
  config.session_store :cookie_store, key: cookie, httponly: true, same_site: :lax,
    secure: Rails.env.production? || Rails.env.staging?, expire_after: 30.days
end
