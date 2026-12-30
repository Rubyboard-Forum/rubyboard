require_relative "../../ops/staging/instance"
require_relative "../../ops/staging/gate"
require_relative "../../ops/staging/mailbox"

stage = Staging::Instance.new
stage.activate!

Rails.application.configure do
  config.secret_key_base = stage.secret("rails", 64)
  config.enable_reloading = false
  config.eager_load = true
  config.consider_all_requests_local = false
  config.action_controller.perform_caching = true
  config.cache_store = :memory_store, { size: 16 * 1024 * 1024 }
  config.active_record.dump_schema_after_migration = false
  config.active_record.attributes_for_inspect = [:id]
  config.assets.server = true
  config.public_file_server.enabled = true
  config.hosts = ["127.0.0.1"]
  config.force_ssl = true
  # Never pin the shared loopback hostname to HTTPS across other local apps.
  config.ssl_options = { hsts: false }
  config.middleware.insert_before 0, Staging::Gate, stage
  config.logger = ActiveSupport::TaggedLogging.logger($stdout)
  config.log_level = :warn
  config.action_mailer.logger = nil
  config.action_mailer.default_url_options = { protocol: "https", host: "127.0.0.1", port: stage.port }
  config.action_mailer.perform_deliveries = true
  config.action_mailer.raise_delivery_errors = true
  config.action_mailer.delivery_method = :stage_file
  ActiveSupport.on_load(:action_mailer) do
    add_delivery_method :stage_file, Staging::Mailbox, folder: stage.mailbox
  end
end
