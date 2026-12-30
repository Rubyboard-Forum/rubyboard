#!/usr/bin/env ruby
# Use a fresh stock installer schema on a disposable private Unix socket.
# This exercises the real forum-move CLI. No media or native PHP execution.
require "json"
require "open3"
require "set"
require "tmpdir"
require "trilogy"
require_relative "../../lib/board_transfer"
require_relative "../../lib/board_transfer/database"
require_relative "../../lib/board_move"
require_relative "../../lib/board_move/package"
require_relative "../../lib/board_move/native_history_store"
require_relative "../../lib/board_move/native_smiley_catalog"

abort "Use a fresh disposable SMF installer database and private Unix socket" unless ENV["DISPOSABLE_TEST"] == "yes" &&
  /\Arb_smilecat45_[a-z0-9_]{1,32}\z/.match?(ENV.fetch("DB_NAME")) && /\Asmfx\d{3,5}_\z/.match?(ENV.fetch("PREFIX")) && File.socket?(ENV.fetch("DB_SOCKET"))
engine = ARGV.one? && ARGV.first
abort "Choose smf20 or smf21" unless BoardMove::SmileyRecord::ENGINES.include?(engine)
source_prefix = ENV.fetch("PREFIX")
destination = ENV.fetch("DEST_ENGINE", engine)
dest_prefix = ENV.fetch("DEST_PREFIX", source_prefix)
abort "Invalid disposable destination" unless BoardMove::ENGINES.include?(destination) && /\A[a-z0-9_]{1,40}\z/.match?(dest_prefix)
abort "Use separate prefixes for different families" if destination != engine && dest_prefix == source_prefix
connection = Trilogy.new(socket: ENV.fetch("DB_SOCKET"), database: ENV.fetch("DB_NAME"), username: ENV.fetch("DB_USER"),
  password: (File.read(ENV["DB_PASSWORD_FILE"]).chomp if ENV["DB_PASSWORD_FILE"]), encoding: "utf8mb4")
abort "Use the private socket-only lab" unless connection.query("SELECT @@skip_networking").rows == [[1]]
source = BoardTransfer::Database.new(connection, source_prefix)
target = BoardTransfer::Database.new(connection, dest_prefix)
cli = File.expand_path("../../bin/forum-move", __dir__)


def check(value, error)
  raise error unless value
end

def invalid!
  yield
  raise "Accepted invalid smiley catalog"
rescue BoardMove::Invalid
  true
end

def snapshot(db, engine)
  unless BoardMove::SmileyRecord::ENGINES.include?(engine)
    stock = engine == "mybb18" ? { "smilies" => "sid", "icons" => "iid" } : { "smilies" => "smiley_id", "icons" => "icons_id" }
    return stock.select { |table, _| db.table_names.include?(table) }.to_h do |table, key|
      [table, db.query("SELECT * FROM {prefix}#{table} ORDER BY #{key}").rows]
    end
  end
  codec = BoardMove::SmileyRecord
  defs = codec::DEFINITION + (engine == "smf20" ? ["filename"] : [])
  result = { "definition" => db.query("SELECT #{defs.join(',')} FROM {prefix}smileys ORDER BY id_smiley").rows.map { |values| defs.zip(values).to_h } }
  if engine == "smf21" && db.table_names.include?("smiley_files")
    result["mapping"] = db.query("SELECT id_smiley,smiley_set,filename FROM {prefix}smiley_files ORDER BY id_smiley,BINARY CONVERT(smiley_set USING utf8mb4)").rows.map { |values| codec::MAPPING.zip(values).to_h }
  end
  names = codec::SETTINGS.map { |name| "'#{name}'" }.join(",")
  result["setting"] = db.query("SELECT variable,value FROM {prefix}settings WHERE BINARY variable IN (#{names}) ORDER BY BINARY variable").rows.map { |values| %w[variable value].zip(values).to_h }
  result
end

def expected_fields(rows)
  rows.group_by { |row| row.fetch("kind") }.transform_values { |entries| entries.sort_by { |row| row.fetch("id") }.map { |row| row.fetch("fields") } }
end

def comparable(rows) = rows.sort_by { |row| row.values_at("catalog", "kind", "id") }

def fixture(path, records, stamp)
  BoardMove::Package.new(path).write("rubyboard") do |out|
    BoardTransfer.new_file(out.discussions) do |file|
      writer = BoardTransfer::Writer.new(file, "rubyboard")
      writer.add("forum", id: 1, name: "Synthetic smiley evidence forum")
      writer.add("topic", id: 1, title: "Synthetic smiley evidence topic", pinned: false, locked: false)
      writer.add("post", id: 1, author: 1, name: "SyntheticSmileyMember", time: stamp, body: "Synthetic discussion")
      writer.finish
    end
    out.add("section", id: 1, name: "Synthetic catalog", position: 1)
    out.add("branch", id: 1, section: 1, parent: 0, position: 1, description: "", access: "staff")
    out.add("member", id: 1, name: "SyntheticSmileyMember", signature: "", status: "active", time: stamp - 100)
    records.each { |row| out.add("smiley_record", **row.except("type")) }
  end
end

begin
  check(source.query("SELECT COUNT(*) FROM {prefix}smileys").rows == [[22]], "Use the untouched 22-definition stock source")
  version = source.query("SELECT value FROM {prefix}settings WHERE variable='smfVersion'").rows.dig(0,0)
  check(version.to_s.start_with?(engine == "smf20" ? "2.0." : "2.1."), "Incorrect native stock release")
  check(!target.table_names.include?("rubyboard_history"), "Destination already has protected history")
  check(source.query("SELECT COUNT(*) FROM {prefix}members").rows == [[0]], "Use the untouched synthetic schema setup")
  Dir.mktmpdir("smiley-catalog-") do |tmp|
    root = Pathname.new(tmp).realpath
    new_dir = ->(name) { root.join(name).tap { |dir| dir.mkdir(0o700) } }
    media = new_dir.call("media")
    keyfile, wrong_key = root.join("history.key"), root.join("other.key")
    BoardMove::HistoryCipher.generate(keyfile)
    BoardMove::HistoryCipher.generate(wrong_key)
    stamp = Time.now.to_i - 100
    perform = lambda do |action, profile, prefix, path, capture: false, key: nil, apply: nil, reject: false|
      env = { "OFFLINE_COPY" => "yes", "PREFIX" => prefix, "MEDIA_ROOT" => media.to_s,
        "PRESERVE_SMILEY_CATALOG" => capture ? "yes" : "no", "PRESERVE_ARTWORK" => "no", "RESTORE_ARTWORK" => "no",
        "HISTORY_KEY_FILE" => key&.to_s, "APPLY" => apply }
      output, error, status = Open3.capture3(env, cli, action, profile, path.to_s)
      check(!(output + error).include?("PRIVATE-SMILEY-FIXTURE"), "Private raw catalog fields leaked into CLI diagnostics")
      check(status.success? != reject, "Unexpected CLI result for #{action} #{profile}: #{error.lines.first}")
      output
    end
    capture = lambda do |name, profile, prefix, enabled, key: nil|
      dir = new_dir.call(name)
      perform.call("read", profile, prefix, dir, capture: enabled, key: key)
      rows, issues = [], []
      BoardMove::Package.new(dir).each do |row|
        rows << row if row["type"] == "smiley_record"
        issues << row if row["type"] == "issue" && row["kind"] == "smiley_record"
        check(!%w[artwork artwork_variant artwork_link].include?(row["type"]), "Metadata catalog activated or read image media")
      end
      [rows, issues]
    end
    stock = snapshot(source, engine)
    rows, = capture.call("opt-out", engine, source_prefix, false)
    check(rows.empty?, "Opt-out captured live smiley metadata")
    rows, issues = capture.call("stock", engine, source_prefix, true)
    check(expected_fields(rows) == stock.reject { |_, entries| entries.empty? }, "Missing stock definition, mapping or settings row")
    if engine == "smf21"
      check(stock.fetch("mapping").empty? && issues.any? { |issue| issue["reason"].include?("22 native SMF smiley definitions have no file mapping") }, "Missing stock mapping evidence")
    end
    # Synthetic historical keys, raw entity/markup-looking strings, blanks,
    # duplicate display codes, unknown visibility flags, max unsigned ID,
    # absent files and a boundary larger than a native 250-row batch.
    source.query("SET SESSION sql_mode='STRICT_ALL_TABLES,NO_ENGINE_SUBSTITUTION,NO_AUTO_VALUE_ON_ZERO'")
    ids = [0, *1000..1255, 65_535]
    ids.each_with_index do |id, index|
      fields = { id_smiley: id, code: index.even? ? ":synthetic:" : "<b>literal</b>", description: "PRIVATE-SMILEY-FIXTURE\0\n#{index}",
        smiley_row: 255, smiley_order: 65_535, hidden: 255 }
      fields[:filename] = "missing-file.gif" if engine == "smf20"
      source.insert("smileys", fields)
    end
    source.query("SET SESSION sql_mode='STRICT_ALL_TABLES,NO_ENGINE_SUBSTITUTION'")
    if engine == "smf21"
      source.insert("smiley_files", id_smiley: -7, smiley_set: "unknown", filename: "missing-file.png")
      source.insert("smiley_files", id_smiley: 1, smiley_set: "fugue", filename: "missing-file.png")
      source.insert("smiley_files", id_smiley: 1, smiley_set: "Ωpack", filename: "unreadable-file.png")
      (1000..1255).each { |id| source.insert("smiley_files", id_smiley: id, smiley_set: "unknown", filename: "missing-file.png") }
    end
    source.query("UPDATE {prefix}settings SET value=CONVERT(X'#{("\0" * 32_767 + "\n" * 32_767 + "x").b.unpack1('H*')}' USING utf8mb4) WHERE BINARY variable='smiley_sets_names'")
    current = snapshot(source, engine)
    rows, issues = capture.call("synthetic", engine, source_prefix, true)
    check(rows.map { |r| r["catalog"] }.uniq.one? && expected_fields(rows) == current, "Native raw catalog lost metadata or batch rows")
    check(rows.any? { |r| r["kind"] == "definition" && r.dig("fields", "id_smiley") == 0 }, "Zero source definition key lost")
    check(rows.find { |r| r["kind"] == "setting" && r.dig("fields", "variable") == "smiley_sets_names" }.dig("fields", "value").bytesize == 65_535, "Maximum stock setting text lost")
    check(!rows.any? { |r| r["fields"].values.include?("smileys_url") || r["fields"].values.include?("smileys_dir") }, "Private storage settings captured")
    check(rows == capture.call("repeat", engine, source_prefix, true).first && current == snapshot(source, engine), "Catalog unstable or native capture wrote data")
    if engine == "smf21"
      check(issues.any? { |issue| issue["reason"].include?("1 native SMF file mappings have no definition") }, "Orphan association not reviewed")
    end
    marker = rows.find { |r| r["kind"] == "definition" && r.dig("fields", "id_smiley") == 0 }
    codec = BoardMove::ProtectedSmiley
    sealed = codec.build(marker, engine: destination, origin: "a" * 32, index: 1)
    check(codec.read(sealed) == marker && sealed["kind"] == "smiley_record_original" && !sealed.key?("expires"), "Wrong protected smiley codec or lifetime")
    invalid! { codec.read(sealed.merge("expires" => stamp+100)) }
    invalid! { BoardMove::SmileyRecord.validate!(marker.merge("fields" => marker.fetch("fields").merge("filename" => nil))) }
    invalid! { BoardMove::SmileyRecord.validate!(marker.merge("kind" => "mapping")) }
    sequence = BoardMove::SmileyRecord::Sequence.new
    rows.reverse_each { |row| sequence.accept(row) }
    check(sequence.finish!, "Reverse ordinal sequence refused")
    invalid! { sequence.accept(rows.first) }
    invalid! do
      seq = BoardMove::SmileyRecord::Sequence.new
      first = rows.find { |r| r["kind"] == "definition" && r["id"] == 1 }
      seq.accept(first)
      seq.accept(first.merge("id" => 2))
    end
    invalid! do
      seq = BoardMove::SmileyRecord::Sequence.new
      seq.accept(rows.find { |r| r["kind"] == "definition" && r["id"] == 2 })
      seq.finish!
    end

    input = new_dir.call("input")
    fixture(input, rows.reverse, stamp)
    baseline = snapshot(target, destination)
    count_table = destination.start_with?("smf") ? "messages" : "posts"
    count = -> { target.query("SELECT COUNT(*) FROM {prefix}#{count_table}").rows.dig(0,0) }
    before = count.call
    perform.call("write", destination, dest_prefix, input, reject: true)
    check(count.call == before && baseline == snapshot(target, destination), "No-key attempt changed native data")
    perform.call("prepare-history", destination, dest_prefix, keyfile, key: keyfile)
    seals = -> { target.query("SELECT seq,SHA2(entry,256) FROM {prefix}rubyboard_history ORDER BY seq").rows }
    uncommitted = seals.call
    trial = perform.call("write", destination, dest_prefix, input, key: keyfile)
    approval = trial[/APPLY=([0-9a-f]{64})/,1] || raise("No native review digest")
    check(count.call == before && seals.call == uncommitted && baseline == snapshot(target, destination), "Trial changed native catalog or protected rows")
    perform.call("write", destination, dest_prefix, input, key: keyfile, apply: "0" * 64, reject: true)
    check(count.call == before && seals.call == uncommitted && baseline == snapshot(target, destination), "Invalid confirmation changed catalog")
    perform.call("write", destination, dest_prefix, input, key: keyfile, apply: approval)
    check(count.call == before + 1 && baseline == snapshot(target, destination), "Catalog write touched native smiley tables or settings")
    archive_rows = seals.call
    perform.call("write", destination, dest_prefix, input, key: keyfile, apply: approval, reject: true)
    check(archive_rows == seals.call && baseline == snapshot(target, destination), "Replay changed protected archive")
    perform.call("check-history", destination, dest_prefix, wrong_key, key: wrong_key, reject: true)
    protected_kinds = JSON.parse(perform.call("check-history", destination, dest_prefix, keyfile, key: keyfile)).fetch("history")
    check(protected_kinds["smiley_record_original"] == rows.size, "Wrong authenticated catalog count")
    raw = target.query("SELECT entry FROM {prefix}rubyboard_history").rows.flatten.join
    check(!raw.include?("PRIVATE-SMILEY-FIXTURE"), "Native protected history contains plaintext")
    returned, = capture.call("returned", destination, dest_prefix, false, key: keyfile)
    check(comparable(returned) == comparable(rows), "Exact protected SMF catalog return failed")
    if source_prefix == dest_prefix
      returned, = capture.call("unchanged", destination, dest_prefix, true, key: keyfile)
      check(comparable(returned) == comparable(rows), "Unchanged current catalog multiplied")
      source.update("smileys", "id_smiley", 1, description: "Changed synthetic local definition")
      changed, = capture.call("changed", destination, dest_prefix, true, key: keyfile)
      check(changed.map { |r| r["catalog"] }.uniq.size == 2 && changed.size == 2 * rows.size, "Changed local catalog replaced original protected evidence")
      check(comparable(changed.select { |r| r["catalog"] == rows.first["catalog"] }) == comparable(rows), "Protected original overwritten")
    end
    puts "#{version} to #{destination}: #{rows.size} stock and synthetic records, raw definition/mapping/settings, batch, opt-out, durable private CLI return, native unchanged, rollback/replay/key and scope checks passed"
  end
ensure
  connection.close
end
