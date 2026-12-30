require_relative "lifecycle"

module Board
  module Runtime
    def self.configure(instance)
      ENV["RUBYBOARD_DATA"] = instance.dir.to_s
      ENV["RUBYBOARD_DATABASE"] = instance.backend
      if instance.postgresql?
        connection = instance.postgres
        Postgres.clear_overrides!
        ENV["RUBYBOARD_DATABASE_URL"] = connection.rails_url
      else
        ENV.delete("RUBYBOARD_DATABASE_URL")
      end
      ENV["RAILS_ENV"] = ENV["RACK_ENV"] = "production"
      ENV["RUBYBOARD_RUNTIME"] = "board"
      ENV.delete("SECRET_KEY_BASE_DUMMY")
      ENV["SECRET_KEY_BASE"] = instance.secret("rails", 64)
    end

    def self.issue_token
      require_relative "../../config/environment"
      abort "An account already exists." if Member.exists?
      OwnerSetup.issue!
    end

    def self.install(instance, empty:, save_host: nil, issue_code: true)
      if instance.postgresql?
        return instance.postgres.with_empty_database do
          migrate_and_claim(instance, empty: empty, save_host: save_host, issue_code: issue_code)
        end
      end
      migrate_and_claim(instance, empty: empty, save_host: save_host, issue_code: issue_code)
    end

    def self.migrate_and_claim(instance, empty:, save_host:, issue_code:)
      instance.install! do |candidate|
        candidate.save_host!(save_host) if save_host
        prepare_database!(candidate, empty: empty, prepare_search: candidate.postgresql?)
        candidate.postgres.register!(candidate.database_identity) if candidate.postgresql?
        issue_token if issue_code
      end
    end
    private_class_method :migrate_and_claim

    def self.prepare_database!(instance, empty:, prepare_search: false)
      configure(instance)
      tasks = ["db:migrate"]
      tasks << "db:seed" unless empty
      # Bulk transfers install these triggers after copying the original rows.
      tasks << "board:prepare_search" if prepare_search
      if instance.postgresql?
        unless system("bin/rails", *tasks, out: File::NULL, err: File::NULL)
          raise "Could not prepare the PostgreSQL schema. The data directory was not installed. Use a fresh empty database before retrying."
        end
      else
        raise "Could not prepare database." unless system("bin/rails", *tasks)
      end
    end
  end
end
