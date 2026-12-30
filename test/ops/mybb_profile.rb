#!/usr/bin/env ruby
# Use two unused disposable prefixes. Optionally clone the profile tables
# from an installed MyBB 1.8 schema via PROFILE_TEMPLATE_PREFIX; no rows are
# copied from that prefix. Otherwise create the matching stock table shape.
require "trilogy"
require "set"
require_relative "../../lib/board_transfer"
require_relative "../../lib/board_transfer/database"
require_relative "../../lib/board_move"
require_relative "../../lib/board_move/mybb_profile"

abort "Set DISPOSABLE_TEST=yes for fresh synthetic profile tables" unless ENV["DISPOSABLE_TEST"] == "yes"
engine, source_prefix, target_prefix = ARGV
abort "Use mybb18 and two distinct nonoverlapping disposable prefixes" unless engine == "mybb18" &&
  [source_prefix, target_prefix].all? { |prefix| prefix && /\A[a-zA-Z0-9_]{1,30}\z/.match?(prefix) } &&
  !source_prefix.start_with?(target_prefix) && !target_prefix.start_with?(source_prefix)
connection = Trilogy.new(socket: ENV.fetch("DB_SOCKET"), database: ENV.fetch("DB_NAME"), username: ENV.fetch("DB_USER"),
  password: (File.read(ENV["DB_PASSWORD_FILE"]).chomp if ENV["DB_PASSWORD_FILE"]), encoding: "utf8mb4")
template = ENV["PROFILE_TEMPLATE_PREFIX"]
abort "Invalid template prefix" if template && !/\A[a-zA-Z0-9_]{1,40}\z/.match?(template)
[source_prefix, target_prefix].each do |prefix|
  db = BoardTransfer::Database.new(connection, prefix)
  abort "Disposable prefix must be unused" unless db.table_names.empty?
  if template
    %w[profilefields userfields datacache].each do |table|
      db.query("CREATE TABLE {prefix}#{table} LIKE #{template}#{table}")
      db.query("ALTER TABLE {prefix}#{table} ENGINE=InnoDB")
    end
  else
    db.query(<<~SQL)
      CREATE TABLE {prefix}profilefields (
        fid SMALLINT UNSIGNED AUTO_INCREMENT PRIMARY KEY, name VARCHAR(100) NOT NULL DEFAULT '',
        description TEXT NOT NULL, disporder SMALLINT UNSIGNED NOT NULL DEFAULT 0, type TEXT NOT NULL,
        regex TEXT NOT NULL, length SMALLINT UNSIGNED NOT NULL DEFAULT 0, maxlength SMALLINT UNSIGNED NOT NULL DEFAULT 0,
        required TINYINT NOT NULL DEFAULT 0, registration TINYINT NOT NULL DEFAULT 0, profile TINYINT NOT NULL DEFAULT 0,
        postbit TINYINT NOT NULL DEFAULT 0, viewableby TEXT NOT NULL, editableby TEXT NOT NULL, postnum SMALLINT UNSIGNED NOT NULL DEFAULT 0,
        allowhtml TINYINT NOT NULL DEFAULT 0, allowmycode TINYINT NOT NULL DEFAULT 0, allowsmilies TINYINT NOT NULL DEFAULT 0,
        allowimgcode TINYINT NOT NULL DEFAULT 0, allowvideocode TINYINT NOT NULL DEFAULT 0
      ) ENGINE=InnoDB DEFAULT CHARACTER SET=utf8mb4
    SQL
    db.query("CREATE TABLE {prefix}userfields (ufid INT UNSIGNED PRIMARY KEY,fid1 TEXT NOT NULL,fid2 TEXT NOT NULL,fid3 TEXT NOT NULL) ENGINE=InnoDB DEFAULT CHARACTER SET=utf8mb4")
    db.query("CREATE TABLE {prefix}datacache (title VARCHAR(50) PRIMARY KEY, cache MEDIUMTEXT NOT NULL) ENGINE=InnoDB DEFAULT CHARACTER SET=utf8mb4")
  end
  db.query("CREATE TABLE {prefix}users (uid INT UNSIGNED PRIMARY KEY,usergroup SMALLINT UNSIGNED NOT NULL,additionalgroups VARCHAR(200) NOT NULL,postnum INT UNSIGNED NOT NULL) ENGINE=InnoDB DEFAULT CHARACTER SET=utf8mb4")
  # The installed MyBB profile definition initially contains only fid1..fid3.
  # Test the stock ACP's dynamic TEXT column form, plus one widened fixture.
  ((4..19).to_a + (21..24).to_a).each do |id|
    db.query("ALTER TABLE {prefix}userfields ADD fid#{id} #{id == 19 ? 'MEDIUMTEXT' : 'TEXT'}")
  end
end
source = BoardTransfer::Database.new(connection, source_prefix)
target = BoardTransfer::Database.new(connection, target_prefix)
target.query("ALTER TABLE {prefix}userfields MODIFY fid17 VARCHAR(2)")
target.query("ALTER TABLE {prefix}userfields MODIFY fid24 TEXT CHARACTER SET latin1")


def definition(id, label, **changes)
  { fid: id, name: label, description: "Definition #{id}", disporder: id, type: "text", regex: "", length: 0,
    maxlength: 0, required: 0, registration: 0, profile: 0, postbit: 0, viewableby: "", editableby: "-1", postnum: 0,
    allowhtml: 0, allowmycode: 0, allowsmilies: 0, allowimgcode: 0, allowvideocode: 0 }.merge(changes)
end

def values(db, member, attributes)
  blanks = (1..19).to_h { |id| ["fid#{id}", ""] }
  db.insert("userfields", blanks.merge("ufid" => member).merge(attributes))
end

def cache_text(value)
  "s:#{value.to_s.bytesize}:\"#{value}\";"
end

def cache_dump(fields, numeric_strings: true)
  rows = fields.each_with_index.map do |field, index|
    entries = field.map do |key, value|
      encoded = value.is_a?(Integer) && !numeric_strings ? "i:#{value};" : cache_text(value)
      cache_text(key) + encoded
    end.join
    "i:#{index};a:#{field.size}:{#{entries}}"
  end.join
  "a:#{fields.size}:{#{rows}}"
end

fields = [
  definition(1, "Private club alias", maxlength: 32),
  definition(2, "Staff-only field", type: "textarea", editableby: ""),
  definition(3, "Public hometown", profile: 1, viewableby: "-1"),
  definition(4, "Private colour", type: "select\nRed\nBlue", editableby: "4"),
  definition(5, "Private options", type: "checkbox\nOne\nTwo\nThree"),
  definition(6, "Unknown extension", type: "extension\nOpaque"),
  definition(7, "Validated field", regex: "^A"),
  definition(8, "Different destination description"),
  definition(9, "Literal only"),
  definition(10, "Short field", type: "textarea", maxlength: 4),
  definition(11, "Missing destination definition"),
  definition(13, "Post minimum", postnum: 20),
  definition(14, "Public postbit", postbit: 1),
  definition(15, "Markup setting", allowmycode: 1),
  definition(16, "Occupied field"),
  definition(17, "Narrow native column"),
  definition(18, "Excluded source member"),
  definition(19, "Unusually wide source field", type: "textarea"),
  definition(20, "Missing value column"),
  definition(21, "Private direction", type: "radio\nNorth\nWest"),
  definition(22, "Private multiselect", type: "multiselect\nA\nB\nC"),
  definition(23, "Group visible", viewableby: "4"),
  definition(24, "Narrow character set")
]
fields.each do |field|
  source.insert("profilefields", field)
  next if field[:fid] == 11
  target.insert("profilefields", field[:fid] == 8 ? field.merge(description: "Changed on this clone") : field)
end
# MyBB mysqli fetches numeric definition columns as strings on many installs.
# A stale source cache must never grant personal download access and a stale
# public destination cache must prevent restoration to an otherwise private field.
source_cache = fields.map { |field| field[:fid] == 21 ? field.merge(editableby: "") : field }
source.insert("datacache", title: "profilefields", cache: cache_dump(source_cache))
target_cache = fields.select { |field| [1,22].include?(field[:fid]) }.map { |field| field[:fid] == 22 ? field.merge(postbit: 1) : field }
target.insert("datacache", title: "profilefields", cache: cache_dump(target_cache, numeric_strings: false))
source.insert("users", uid: 1, usergroup: 2, additionalgroups: "4", postnum: 10)
source.insert("users", uid: 2, usergroup: 2, additionalgroups: "", postnum: 0)
source.insert("users", uid: 99, usergroup: 2, additionalgroups: "", postnum: 0)
target.insert("users", uid: 101, usergroup: 2, additionalgroups: "", postnum: 0)
target.insert("users", uid: 102, usergroup: 2, additionalgroups: "", postnum: 0)
raw = {
  "fid1" => "Café & bikes", "fid2" => "Internal synthetic note\nLine two", "fid3" => "Public example", "fid4" => "Blue", "fid5" => "One\nThree",
  "fid6" => "Opaque extension value", "fid7" => "Alice", "fid8" => "Original text", "fid9" => "<script>synthetic</script>",
  "fid10" => "Long text", "fid11" => "Missing destination", "fid12" => "Orphan value", "fid13" => "Fewer posts",
  "fid14" => "Shared postbit", "fid15" => "Rendered field", "fid17" => "abc", "fid19" => "z" * (256 * 1024 + 1),
  "fid21" => "West", "fid22" => "A\nB", "fid23" => "Group-facing data", "fid24" => "Festival 🎈"
}
values(source, 1, raw)
values(source, 2, { "fid4" => "Red", "fid9" => "https://example.invalid/", "fid16" => "New value", "fid21" => "South" })
values(source, 99, { "fid18" => "Excluded owner" })

notes = []
issue = ->(kind, member, reason) { notes << [kind, member, reason] }
rows = []
source.snapshot do
  BoardMove::MybbProfile.new(source, engine).read(members: Set[1,2], issue: issue) { |row| rows << row }
end
by_key = rows.to_h { |row| [[row.fetch("member"), row.fetch("field")], row] }
fetch = ->(member, field) { by_key.fetch([member, "fid#{field}"]) }
raise "Unmapped or oversized value retained" if by_key.key?([99,"fid18"]) || by_key.key?([1,"fid19"])
raise "Source value changed before archive" unless raw.reject { |key, _| key == "fid19" }.all? { |field, value| by_key.fetch([1,field])["value"] == value }
raise "Invalid fingerprints or privacy marker" unless rows.all? { |row| /\A[a-f0-9]{64}\z/.match?(row["fingerprint"]) && [true,false].include?(row["personal"]) }
raise "Personal visibility incorrectly inferred" unless fetch.call(1,1)["personal"] && !fetch.call(1,2)["personal"] && fetch.call(1,4)["personal"] &&
  !fetch.call(2,4)["personal"] && !fetch.call(1,6)["personal"] && !fetch.call(1,7)["personal"] && !fetch.call(1,9)["personal"] &&
  !fetch.call(1,12)["personal"] && !fetch.call(1,13)["personal"] && !fetch.call(1,21)["personal"]
raise "Unsupported evidence omitted silently" unless notes.any? { |_, _, reason| reason.include?("fid6") && reason.include?("unsupported") } &&
  notes.any? { |_, _, reason| reason.include?("fid12") && reason.include?("no valid MyBB field definition") } &&
  notes.any? { |_, _, reason| reason.include?("fid19") && reason.include?("oversized") }

before = target.query("SELECT * FROM {prefix}profilefields ORDER BY fid").rows
adapter = BoardMove::MybbProfile.new(target, engine)
target.snapshot(write: true, commit: true) do
  [1,2,4,5,13,21].each { |field| raise "Private matching field was not restored" unless adapter.write(fetch.call(1,field), member: 101, issue: issue) }
  raise "Stale public cache allowed restore" if adapter.write(fetch.call(1,22), member: 101, issue: issue)
  target.query("UPDATE {prefix}datacache SET cache='O:8:\"stdClass\":0:{}' WHERE title='profilefields'")
  raise "Unsupported cache allowed restore" if BoardMove::MybbProfile.new(target, engine).write(fetch.call(1,22), member: 101, issue: issue)
  reviewed_cache = cache_dump(fields.select { |field| [1,22].include?(field[:fid]) }).unpack1("H*")
  target.query("UPDATE {prefix}datacache SET cache=CONVERT(X'#{reviewed_cache}' USING utf8mb4) WHERE title='profilefields'")
  adapter = BoardMove::MybbProfile.new(target, engine)
  raise "Reviewed cache did not permit literal restore" unless adapter.write(fetch.call(1,22), member: 101, issue: issue)
  raise "Nonpersonal private matching field was not restored" unless adapter.write(fetch.call(2,4), member: 102, issue: issue)
  target.update("userfields", "ufid", 102, "fid16" => "Existing value")
  [3,6,7,8,9,10,11,12,14,15,17,23,24].each { |field| raise "Unexpected profile restore for fid#{field}" if adapter.write(fetch.call(1,field), member: 101, issue: issue) }
  [9,16,21].each { |field| raise "Unsafe or occupied value replaced" if adapter.write(fetch.call(2,field), member: 102, issue: issue) }
  raise "Tampered fingerprint accepted" if adapter.write(fetch.call(1,1).merge("fingerprint" => "0" * 64), member: 101, issue: issue)
  raise "Idempotent equal value failed" unless adapter.write(fetch.call(1,1), member: 101, issue: issue)
  raise "Missing user accepted" if adapter.write(fetch.call(1,1), member: 103, issue: issue)
end
raise "Field definitions changed" unless before == target.query("SELECT * FROM {prefix}profilefields ORDER BY fid").rows
stored = target.query("SELECT fid1,fid2,fid3,fid4,fid5,fid6,fid7,fid8,fid9,fid10,fid11,fid13,fid14,fid15,fid17 FROM {prefix}userfields WHERE ufid=101").rows.first
raise "Private field storage changed or unsafe values written" unless stored == [raw["fid1"],raw["fid2"],"",raw["fid4"],raw["fid5"],"","","","","","",raw["fid13"],"","",""]
raise "Additional field types or charset guard failed" unless target.query("SELECT fid21,fid22,fid23,fid24 FROM {prefix}userfields WHERE ufid=101").rows.first == ["West","A\nB","",""]
raise "Existing value overwritten" unless target.query("SELECT fid4,fid9,fid16 FROM {prefix}userfields WHERE ufid=102").rows.first == ["Red","","Existing value"]
absent = BoardMove::MybbProfile.new(BoardTransfer::Database.new(connection, "#{source_prefix}none_"), engine)
absent.read(members: Set[1], issue: issue) { raise "Absent profile tables yielded a value" }
raise "Absent profile tables accepted a restore" if absent.write(fetch.call(1,1), member: 101, issue: issue)
raise "Issue disclosed profile contents" if notes.any? { |_, _, reason| [raw["fid2"], raw["fid9"], raw["fid6"], "New value", "Existing value"].any? { |value| reason.include?(value) } }
connection.close
puts "mybb18: exact private field matches, raw archive evidence, owner visibility, malformed/public values and existing-value protection passed"
