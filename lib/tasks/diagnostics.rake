namespace :board do
  desc "Install the PostgreSQL index triggers before allowing web requests"
  task prepare_search: :environment do
    PostSearch::Index.ensure_ready! if ApplicationRecord.connection_db_config.adapter == "postgresql"
  end

  desc "Print operator diagnostics without member details or message bodies"
  task status: :environment do
    db = ActiveRecord::Base.connection
    usage = BoardUsage.new
    puts JSON.pretty_generate(
      environment: Rails.env, rails: Rails.version, ruby: RUBY_VERSION,
      database_adapter: db.adapter_name,
      database_version: db.database_version.to_s,
      database_bytes: usage.database,
      schema: db.pool.migration_context.current_version, migrations_pending: db.pool.migration_context.needs_migration?,
      read_only: BoardSetting.current.read_only?, registration: RegistrationSetting.current,
      stored_media_bytes: usage.media, media_limit_bytes: MediaBudget.limit,
      mail_enabled: ActionMailer::Base.perform_deliveries, mail_period: MailBudget.period,
      mail_attempts_charged: MailBudget.used, mail_limit: MailBudget.limit,
      alert_retries: usage.retries,
      last_local_snapshot: usage.latest_snapshot&.iso8601
    )
  end
end
