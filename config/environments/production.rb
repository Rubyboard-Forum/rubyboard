require_relative "../../ops/board/instance"

abort "Start an installed board with bin/board." unless ENV["RUBYBOARD_RUNTIME"] == "board"
abort "External database overrides are disabled." if ENV["DATABASE_URL"] || ENV["PRIMARY_DATABASE_URL"]
installation = Board::Instance.new(backend: ENV["RUBYBOARD_DATABASE"]).check_directory!
ENV["RUBYBOARD_DATABASE"] = installation.backend
if installation.postgresql?
  require_relative "../../ops/board/postgres"
  connection = Board::Postgres.new(ENV["RUBYBOARD_DATABASE_URL"])
  if installation.database_url && installation.postgres.rails_url != connection.rails_url
    abort "RUBYBOARD_DATABASE_URL differs from the private database settings."
  end
  Board::Postgres.clear_overrides!
elsif ENV["RUBYBOARD_DATABASE_URL"]
  abort "Unset RUBYBOARD_DATABASE_URL when using SQLite."
end
host = Board::Instance.validate_environment!
smtp = ENV["RUBYBOARD_SMTP_HOST"].presence

Rails.application.configure do
  config.secret_key_base = installation.secret("rails", 64)
  config.enable_reloading = false
  config.eager_load = true
  config.consider_all_requests_local = false
  config.action_controller.perform_caching = true
  config.cache_store = :memory_store, { size: 32 * 1024 * 1024 }
  config.active_record.dump_schema_after_migration = false
  config.active_record.attributes_for_inspect = [:id]
  config.assets.server = true
  config.public_file_server.enabled = true
  config.hosts = [host]
  config.force_ssl = true
  config.ssl_options = { hsts: { subdomains: false } }
  config.logger = ActiveSupport::TaggedLogging.logger($stdout)
  config.log_level = :warn
  config.active_support.report_deprecations = false
  config.i18n.fallbacks = true
  config.action_mailer.logger = nil
  config.action_mailer.default_url_options = { host: host, protocol: "https" }
  config.action_mailer.raise_delivery_errors = true
  config.action_mailer.perform_deliveries = smtp.present?
  if smtp
    password = installation.key("smtp")
    abort "Check keys/smtp ownership and permissions." unless password.file? && !password.symlink? &&
      password.stat.owned? && password.stat.nlink == 1 && (password.stat.mode & 0o077).zero?
    abort "Configure the SMTP host, credentials and sender address." unless Board::Instance::HOSTNAME.match?(smtp) &&
      ENV["RUBYBOARD_SMTP_USER"].present? && password.read.strip.present? &&
      URI::MailTo::EMAIL_REGEXP.match?(ENV["RUBYBOARD_MAIL_FROM"].to_s)
    config.action_mailer.delivery_method = :smtp
    config.action_mailer.smtp_settings = {
      address: smtp, port: 587, domain: host, user_name: ENV.fetch("RUBYBOARD_SMTP_USER"),
      password: password.read.strip, authentication: :plain,
      enable_starttls: true, enable_starttls_auto: false, openssl_verify_mode: "peer",
      open_timeout: 5, read_timeout: 10
    }
  end
end
