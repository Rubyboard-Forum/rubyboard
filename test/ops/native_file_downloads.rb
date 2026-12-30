#!/usr/bin/env ruby
# Use a private socket and the populated, disposable forum_move templates.
require "securerandom"
require "trilogy"
require_relative "../../lib/board_transfer"
require_relative "../../lib/board_transfer/database"
require_relative "../../lib/board_move"
require_relative "../../lib/board_move/file_downloads"

template, root = ENV.values_at("TEMPLATE_DB", "TEMPLATE_PREFIX")
abort "Choose a disposable synthetic schema and private socket" unless ENV["DISPOSABLE_TEST"] == "yes" &&
  File.socket?(ENV.fetch("DB_SOCKET")) && template&.match?(/\Arb_[a-z0-9_]{1,48}\z/) && root&.match?(/\Aqa[0-9]+\z/)
connection = Trilogy.new(socket: ENV.fetch("DB_SOCKET"), username: ENV.fetch("DB_USER"),
  password: (File.read(ENV["DB_PASSWORD_FILE"]).chomp if ENV["DB_PASSWORD_FILE"]), encoding: "utf8mb4")
abort "Socket-only lab required" unless connection.query("SELECT @@skip_networking").rows == [[1]]

def rejects
  yield
  raise "Expected the counter to be rejected"
rescue BoardMove::Invalid
  true
end

schema = "rb_downloads_#{SecureRandom.hex(6)}"
connection.query("CREATE DATABASE #{schema} CHARACTER SET utf8mb4")
begin
  connection.query("USE #{schema}")
  profiles = { "phpbb30" => "p30", "phpbb31" => "p31", "phpbb32" => "p32", "phpbb33" => "phpbb",
    "smf20" => "s20", "smf21" => "smf", "mybb18" => "mybb" }
  profiles.each do |engine, suffix|
    db = BoardTransfer::Database.new(connection, "#{suffix}_")
    table = "#{template}.#{root}#{suffix}_attachments"
    db.query("CREATE TABLE {prefix}attachments LIKE #{table}")
    db.query("ALTER TABLE {prefix}attachments ENGINE=InnoDB")
    db.query("INSERT INTO {prefix}attachments SELECT * FROM #{table} LIMIT 1")
    key = engine.start_with?("phpbb") ? "download_count" : "downloads"
    maximum = engine == "mybb18" ? 2**32 - 1 : 2**24 - 1
    adapter = BoardMove::FileDownloads.new(db, engine)
    read = -> { db.query("SELECT #{adapter.select_column(joined: true)} FROM {prefix}attachments a").rows }
    db.query("UPDATE {prefix}attachments SET #{key}=0")
    db.snapshot(write: true) do
      field, value = adapter.fields("downloads" => maximum).first
      raise "Wrong native field" unless field == key && value == maximum
      db.query("UPDATE {prefix}attachments SET #{field}=#{value}")
      raise "Count changed" unless read.call == [[maximum]]
      rejects { adapter.fields("downloads" => maximum + 1) }
      raise "Overflow changed the original" unless read.call == [[maximum]]
    end
    raise "Rehearsal left a changed count" unless read.call == [[0]]
    db.query("ALTER TABLE {prefix}attachments DROP COLUMN #{key}")
    fallback = BoardMove::FileDownloads.new(db, engine)
    raise "Invented a native field" unless fallback.fields({}).empty? && fallback.select_column == "0"
    rejects { fallback.fields("downloads" => 1) }
    puts "#{engine} checked maximum #{maximum}, overflow, rollback, and missing column"
  end
ensure
  connection.query("DROP DATABASE #{schema}")
  connection.close
end
