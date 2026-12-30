#!/usr/bin/env ruby
# Standalone adapter and sequence regression. The synthetic database records
# queries to verify the narrow native field allowlist, with no lab or network.
require "json"
require "digest"
require_relative "../../lib/board_transfer"
require_relative "../../lib/board_move"
require_relative "../../lib/board_move/history_record"
require_relative "../../lib/board_move/native_notice"

class NoticeTestDatabase
  Result = Struct.new(:rows)
  NAMES = %w[contact_admin_info contact_admin_info_uid contact_admin_info_bitfield contact_admin_info_flags].freeze
  attr_reader :queries
  attr_accessor :fields, :tables, :columns, :switch, :mutate_on_second_read

  def initialize(text, uid: "", bitfield: "", flags: "7", switch: "0")
    @fields = NAMES.zip([text, uid, bitfield, flags]).to_h.merge("unrelated_secret" => "PRIVATE CONFIG EXCLUSION")
    @tables = %w[config_text config]
    @columns = [["config_name", "varchar(255)", "utf8mb3_bin", "NO", "PRI"], ["config_value", "mediumtext", "utf8mb3_bin", "NO", ""]]
    @switch = switch
    @queries = []
    @reads = 0
  end

  def table_names = @tables

  def query(sql)
    normalized = sql.gsub(/\s+/, " ").strip
    @queries << normalized
    rows = case normalized
    when "SHOW FULL COLUMNS FROM {prefix}config_text"
      @columns
    when "SHOW COLUMNS FROM {prefix}config"
      [["config_name"], ["config_value"], ["is_dynamic"]]
    when "SELECT config_value FROM {prefix}config WHERE BINARY config_name='contact_admin_form_enable'"
      @switch.nil? ? [] : [[@switch]]
    when /\ASELECT config_name, OCTET_LENGTH\(config_value\), IF\(OCTET_LENGTH\(config_value\)<=([0-9]+),config_value,NULL\) FROM \{prefix\}config_text WHERE BINARY config_name IN \(([^)]+)\) ORDER BY config_name\z/
      limit, names = Regexp.last_match.captures
      raise "Unrelated config_text keys requested" unless names == NAMES.map { |name| "'#{name}'" }.join(",")
      @reads += 1
      if @reads == 2 && @mutate_on_second_read
        @fields["contact_admin_info"] = @mutate_on_second_read
      end
      NAMES.sort.filter_map do |name|
        value = @fields[name]
        [name, value.bytesize, value.bytesize <= limit.to_i ? value : nil] if value
      end
    when /\ASELECT SUBSTRING\(CAST\(config_value AS BINARY\),([0-9]+),([0-9]+)\), OCTET_LENGTH\(config_value\) FROM \{prefix\}config_text WHERE BINARY config_name='contact_admin_info'\z/
      offset, length = Regexp.last_match.captures.map(&:to_i)
      raise "Unbounded native notice query" unless length.between?(1, BoardMove::NoticeRecord::PART_BYTES)
      text = @fields.fetch("contact_admin_info")
      [[text.b.byteslice(offset - 1, length), text.bytesize]]
    else
      raise "Unexpected database query"
    end
    Result.new(rows)
  end
end

class NoticeTestPackage
  attr_reader :rows
  def initialize(rows = []) = @rows = rows
  def each(&block) = @rows.each(&block)
  def add(kind, **row) = @rows << row.merge("type" => kind)
end

class NoticeTestHistory
  attr_reader :rows
  def initialize(rows = []) = @rows = rows
  def prepared? = true
  def catalog_hashes(codec)
    index = BoardMove::CatalogIndex.new(codec)
    @rows.each { |row| index.add(row) }
    index.hashes
  end
  def each_catalog_row(_codec, &block) = @rows.each(&block)
  def save_catalog_row(_codec, row) = @rows << row
end

def check(value, error)
  raise error unless value
end

def rejected(message = nil)
  yield
  raise "Expected rejected contact notice"
rescue BoardMove::Invalid => error
  raise "Wrong rejection" if message && !error.message.include?(message)
  check(!error.message.include?("Private fixture"), "Capture disclosed original text in rejection")
end

def capture(db, engine, preserve: true, history: NoticeTestHistory.new)
  ENV["PRESERVE_NOTICES"] = preserve ? "yes" : "no"
  package = NoticeTestPackage.new
  issues = []
  BoardMove::NativeNotice.new(db, engine, issue: ->(*row) { issues << row }).export(package, history: history)
  [package.rows, issues]
end

native_text = { "phpbb31" => "[b:abcd1234]Private fixture[/b:abcd1234] &amp;\r\n[b]literal[/b]",
  "phpbb32" => "<r><B><s>[b]</s>Private fixture<e>[/b]</e></B></r>",
  "phpbb33" => "<t>Private fixture &amp; &lt;literal&gt; 😀\r\nhttps://example.invalid</t>" }
normal = []
native_text.each do |engine, text|
  uid = engine == "phpbb31" ? "abcd1234" : ""
  bitfield = engine == "phpbb31" ? "QA==" : ""
  db = NoticeTestDatabase.new(text, uid: uid, bitfield: bitfield, flags: "5", switch: "0")
  check(capture(db, engine, preserve: false).first.empty? && db.queries.empty?, "Flag disabled still queried native notice")
  rows, issues = capture(db, engine)
  check(rows.one? && issues.empty? && rows.first["kind"] == "notice" && rows.first["id"] == 1, "Missing native contact notice")
  check(rows.first["fields"] == { "text" => text, "uid" => uid, "bitfield" => bitfield, "flags" => "5", "enabled" => 0 }, "Notice or native metadata changed")
  check(capture(db, engine).first == rows, "Capture changed stable catalog")
  check(db.queries.none? { |sql| sql.include?("unrelated_secret") }, "Capture consulted unrelated configuration")
  normal.concat(rows)
end

unknown = NoticeTestDatabase.new("Private fixture", switch: nil)
rows, issues = capture(unknown, "phpbb33")
check(rows.first.dig("fields", "enabled").nil? && issues.any? { |issue| issue[2].include?("unrecognized") }, "Missing enable state was inferred")
unknown.switch = "1"
check(capture(unknown, "phpbb33").first.first.dig("fields", "enabled") == 1, "Enabled flag not preserved")
empty = NoticeTestDatabase.new("")
check(capture(empty, "phpbb33").first.empty? && empty.queries.none? { |sql| sql.include?("contact_admin_form_enable") }, "Empty notice invented a record")
no_fields = NoticeTestDatabase.new("")
NoticeTestDatabase::NAMES.each { |name| no_fields.fields.delete(name) }
check(capture(no_fields, "phpbb33").first.empty?, "Missing stock notice invented content")
partial = NoticeTestDatabase.new("Private fixture")
partial.fields.delete("contact_admin_info_uid")
rejected("Incomplete") { capture(partial, "phpbb33") }
missing = NoticeTestDatabase.new("Private fixture")
missing.tables = []
check(capture(missing, "phpbb33").first.empty?, "Missing native table invented content")
wrong_schema = NoticeTestDatabase.new("Private fixture")
wrong_schema.columns[1][1] = "mediumblob"
rejected("schema") { capture(wrong_schema, "phpbb31") }
wrong_charset = NoticeTestDatabase.new("Private fixture")
wrong_charset.columns[1][2] = "latin1_swedish_ci"
rejected("schema") { capture(wrong_charset, "phpbb32") }
malformed = [NoticeTestDatabase.new("Private fixture", uid: "123456789"), NoticeTestDatabase.new("Private fixture", uid: "[tag]"),
  NoticeTestDatabase.new("Private fixture", bitfield: "not base64"), NoticeTestDatabase.new("Private fixture", bitfield: "YQ==" * 64),
  NoticeTestDatabase.new("Private fixture", flags: "8"), NoticeTestDatabase.new("Private fixture", flags: "0x7")]
malformed.each { |db| rejected("parser metadata") { capture(db, "phpbb33") } }
changed = NoticeTestDatabase.new("First version")
changed.mutate_on_second_read = "Other version"
rejected("changed during capture") { capture(changed, "phpbb33") }

# Same NativeCatalog path supports all seven destinations without reading or
# mutating their native notice configuration. Dedup and conflict checks use
# content identity, not current live contact settings.
BoardMove::ENGINES.each do |engine|
  db = NoticeTestDatabase.new("Destination private text")
  history = NoticeTestHistory.new
  adapter = BoardMove::NativeNotice.new(db, engine, issue: ->(*) {})
  adapter.apply(NoticeTestPackage.new(normal.reverse), history: history)
  check(db.queries.empty?, "Applying protected notice altered native config")
  check(capture(db, engine, preserve: false, history: history).first.sort_by { |row| row["catalog"] } == normal.sort_by { |row| row["catalog"] }, "Protected notices did not return")
  adapter.apply(NoticeTestPackage.new(normal), history: history)
  check(history.rows.size == normal.size, "Duplicate notice catalog multiplied")
  change = normal.first.merge("fields" => normal.first["fields"].merge("text" => "Different"))
  rejected("Conflicting") { adapter.apply(NoticeTestPackage.new([change]), history: history) }
end
%w[phpbb30 mybb18 smf20 smf21].each do |engine|
  db = NoticeTestDatabase.new("No native contact notice")
  check(capture(db, engine).first.empty? && db.queries.empty?, "Unsupported stock profile was queried")
end

# The maximum storage size uses a four-byte character across a byte boundary.
# Verify every complete byte via a digest and part count without joining parts.
limit = BoardMove::NoticeRecord::PART_BYTES
max = BoardMove::NoticeRecord::MAX_BYTES
large = "x" * (limit - 3) + "😀" + "z" * (max - limit - 1)
db = NoticeTestDatabase.new(large, flags: "0", switch: "1")
maximal, = capture(db, "phpbb33")
parent = maximal.find { |row| row["kind"] == "notice" }
parts = maximal.select { |row| row["kind"] == "part" }.sort_by { |row| row["id"] }
digest = Digest::SHA256.new
check(parts.size == BoardMove::NoticeRecord::MAX_PARTS && parts.first.dig("fields", "text").bytesize == limit - 3, "UTF-8 part boundary or count changed")
parts.each { |row| digest.update(row.dig("fields", "text")) }
check(parent.dig("fields", "bytes") == max && parent.dig("fields", "parts") == parts.size && digest.hexdigest == Digest::SHA256.hexdigest(large), "Maximum notice bytes changed")
seq = BoardMove::NoticeRecord::Sequence.new
maximal.reverse_each { |row| seq.accept(row) }
check(seq.finish!, "Out-of-order maximum notice refused")
rejected { seq.accept(parts.first) }
rejected do
  seq = BoardMove::NoticeRecord::Sequence.new
  seq.accept(parts.first)
  seq.finish!
end
rejected do
  seq = BoardMove::NoticeRecord::Sequence.new
  seq.accept(parent)
  parts.drop(1).each { |part| seq.accept(part) }
  seq.finish!
end
bad_size = parent.merge("fields" => parent["fields"].merge("bytes" => max - 1))
rejected do
  seq = BoardMove::NoticeRecord::Sequence.new
  seq.accept(bad_size)
  parts.each { |part| seq.accept(part) }
  seq.finish!
end
# Shared reason/notice reader refuses truncated SQL results and invalid bytes.
rejected("changed") do
  BoardMove::Utf8Mediumtext.each_part(limit + 1, fetch: ->(*) { ["x", limit + 1] }, label: "fixture") { |_| }
end
rejected("encoding") do
  bad = "\xff".b * (limit + 1)
  BoardMove::Utf8Mediumtext.each_part(limit + 1, fetch: ->(offset, length) { [bad.byteslice(offset - 1, length), limit + 1] }, label: "fixture") { |_| }
end
puts "Native contact notice unit coverage passed: all seven protected profiles, 3.1/3.2/3.3 raw capture, schema/parser bounds, optional enable state, catalog conflict, #{max} bytes / #{parts.size} UTF-8 parts, shared reader invalidation."
