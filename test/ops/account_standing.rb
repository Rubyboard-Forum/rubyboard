#!/usr/bin/env ruby
# Actual stock table shapes from the prior synthetic schema fixtures. This
# script creates and deletes its own database; it never copies account data.
# DISPOSABLE_TEST=yes TEMPLATE_DB=rb_draft40_40206 TEMPLATE_PREFIX=qa40206 ruby test/ops/account_standing.rb
require "trilogy"
require "securerandom"
require_relative "../../lib/board_transfer"
require_relative "../../lib/board_transfer/database"
require_relative "../../lib/board_move/account_standing"

standing = BoardMove::AccountStanding
template, base = ENV.values_at("TEMPLATE_DB", "TEMPLATE_PREFIX")
abort "Use synthetic local fixtures only" unless ENV["DISPOSABLE_TEST"] == "yes" &&
  File.socket?(ENV.fetch("DB_SOCKET")) && template&.match?(/\Arb_[a-z0-9_]{1,48}\z/) && base&.match?(/\Aqa[0-9]+\z/)
connection = Trilogy.new(socket: ENV.fetch("DB_SOCKET"), username: ENV.fetch("DB_USER"),
  password: (File.read(ENV["DB_PASSWORD_FILE"]).chomp if ENV["DB_PASSWORD_FILE"]), encoding: "utf8mb4")
abort "Use a private socket-only lab" unless connection.query("SELECT @@skip_networking").rows == [[1]]

def check(pass, message)
  raise message unless pass
end

schema = "rb_standing48_#{SecureRandom.hex(6)}"
connection.query("CREATE DATABASE #{schema} CHARACTER SET utf8mb4")
begin
  connection.query("USE #{schema}")
  profiles = {"phpbb30"=>"p30","phpbb31"=>"p31","phpbb32"=>"p32","phpbb33"=>"phpbb","smf20"=>"s20","smf21"=>"smf","mybb18"=>"mybb"}
  profiles.each do |engine, suffix|
    db = BoardTransfer::Database.new(connection, "standing_#{suffix}_")
    check(standing.context(db, engine).empty?, "Absent table invented settings")
    table, name, value, seeds, expected = if engine.start_with?("phpbb")
      ["config","config_name","config_value", {"new_member_post_limit"=>"3","warnings_expire_days"=>"30"},
        {"new_member_post_limit"=>3,"warnings_expire_days"=>30}]
    elsif engine.start_with?("smf")
      ["settings","variable","value", {"warning_settings"=>"1,20,4","warning_watch"=>"10","warning_moderate"=>"35","warning_mute"=>"60","postmod_active"=>"1"},
        {"warning_enable"=>1,"warning_decrement"=>4,"warning_watch"=>10,"warning_moderate"=>35,"warning_mute"=>60,"postmod_active"=>1}]
    else
      ["settings","name","value", {"enablewarningsystem"=>"1","maxwarningpoints"=>"15","coppa"=>"enabled"},
        {"enablewarningsystem"=>1,"maxwarningpoints"=>15,"coppa"=>"enabled"}]
    end
    prefix = "#{base}#{suffix}_"
    db.query("CREATE TABLE {prefix}#{table} LIKE #{template}.#{prefix}#{table}")
    db = BoardTransfer::Database.new(connection, "standing_#{suffix}_")
    insert = lambda do |key, raw|
      row = {name=>key,value=>raw}
      row.merge!("description"=>"", "optionscode"=>"") if engine == "mybb18"
      db.insert(table, row)
    end
    seeds.each { |key, raw| insert.call(key, raw) }
    insert.call("unrelated_setting", "must never be included")
    original = db.query("SELECT * FROM {prefix}#{table}").rows
    check(standing.context(db,engine)==expected, "Verified stock settings changed")
    check(standing.valid_context?(engine,expected), "Context rejected stock shape")
    check(db.query("SELECT * FROM {prefix}#{table}").rows==original, "Reader changed native settings")
    key = seeds.keys.last
    db.query("UPDATE {prefix}#{table} SET #{value}='bad' WHERE BINARY #{name}='#{key}'")
    check(standing.context(db,engine)==expected.except(key), "Invalid setting not omitted")
    if engine.start_with?("smf")
      db.query("UPDATE {prefix}#{table} SET #{value}='1,20,nope' WHERE BINARY #{name}='warning_settings'")
      check(standing.context(db,engine)==expected.except("postmod_active","warning_enable","warning_decrement"), "Malformed tuple partly accepted")
    end

    # Malformed legacy/plugin layouts: exact duplicated values (even if
    # identical) and case lookalikes must never become verified settings.
    reduced = BoardTransfer::Database.new(connection, "reduced_#{suffix}_")
    reduced.query("CREATE TABLE {prefix}#{table} (#{name} VARCHAR(255) COLLATE utf8mb4_general_ci) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4")
    check(standing.context(reduced,engine).empty?, "Missing value column invented settings")
    reduced.query("ALTER TABLE {prefix}#{table} ADD #{value} TEXT")
    seeds.each { |setting, raw| reduced.insert(table, name=>setting.upcase, value=>raw) }
    check(standing.context(reduced,engine).empty?, "Wrong-case settings accepted")
    seeds.each { |setting, raw| reduced.insert(table, name=>setting, value=>raw) }
    check(standing.context(reduced,engine)==expected, "Exact setting lost to case lookalike")
    reduced.insert(table, name=>key, value=>seeds.fetch(key))
    check(standing.context(reduced,engine)==expected.except(key), "Duplicate setting accepted")
    # Ensure unneeded oversized values are bounded before returning SQL data.
    reduced.query("UPDATE {prefix}#{table} SET #{value}=REPEAT('9',4096) WHERE BINARY #{name}='#{seeds.keys.first}'")
    recovered = standing.context(reduced,engine)
    omitted = [key] + (engine.start_with?("smf") ? %w[warning_enable warning_decrement] : [seeds.keys.first])
    check(recovered==expected.except(*omitted), "Oversized value not omitted")
    puts "#{engine}: stock context, bounded malformed and duplicate settings, exact-case selection, reduced schemas and read-only capture passed"
  end
ensure
  connection.query("DROP DATABASE #{schema}")
  connection.close
end
