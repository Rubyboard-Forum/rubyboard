# Run with bin/rails runner on the isolated PostgreSQL rehearsal database.
# LAB_ROOT contains the private from-native, from-pg, returned and receipt files.
abort "Use a disposable PostgreSQL test database and DISPOSABLE_TEST=yes" unless Rails.env.test? &&
  ENV["DISPOSABLE_TEST"] == "yes" && ApplicationRecord.connection_db_config.adapter == "postgresql" &&
  ApplicationRecord.connection_db_config.database.match?(/\A[a-z0-9_]+_test\z/)

require "json"
require Rails.root.join("lib/board_transfer")
require Rails.root.join("lib/board_move")
require Rails.root.join("lib/board_move/package")
root = Pathname.new(ENV.fetch("LAB_ROOT"))
def check(value, message)
  raise message unless value
end
def snapshot(path)
  package = BoardMove::Package.new(path)
  records = Hash.new { |h,k| h[k] = {} }
  package.each { |r| records[r["type"]][r["id"]] = r if %w[member section branch].include?(r["type"]) }
  discussions = Hash.new { |h,k| h[k] = {} }
  forum = topic = nil
  BoardTransfer::Reader.new(package.discussions).each do |r|
    case r["type"]
    when "forum" then forum = r["id"]
    when "topic"
      topic = r["id"]
      discussions["topic"][topic] = { "forum" => forum }
    when "post"
      discussions["post"][r["id"]] = r.merge("topic" => topic, "forum" => forum)
      discussions["topic"][topic] ||= { "forum" => forum }
    end
    discussions[r["type"]][r["id"]] = (discussions[r["type"]][r["id"]] || {}).merge(r) if %w[forum topic].include?(r["type"])
  end
  [package, records, discussions]
end
before, source_records, source_topics = snapshot(root.join("from-native"))
pg, _pg_records, pg_topics = snapshot(root.join("from-pg"))
after, returned_records, returned_topics = snapshot(root.join("returned"))
receipt = root.join("receipt.jsonl").each_line.map { |line| JSON.parse(line) }
back = receipt.select { |r| r["kind"] }.group_by { |r| r["kind"] }.transform_values { |rows| rows.to_h { |r| [r["source"], r["destination"]] } }
refs = ImportReference.where(source: "phpbb-lab").pluck(:kind, :original_id, :local_id).group_by(&:first).transform_values { |rows| rows.to_h { |_, old, local| [old, local] } }
stats = {}
{ "member" => ["author", source_records, returned_records], "forum" => ["forum", source_topics, returned_topics], "topic" => ["topic", source_topics, returned_topics], "post" => ["post", source_topics, returned_topics] }.each do |kind, (ref_kind, original, returned)|
  mapping = refs.fetch(ref_kind)
  fields = case kind
  when "member" then %w[name email time status signature]
  when "forum" then %w[name]
  when "topic" then %w[title pinned locked views]
  when "post" then %w[body subject time]
  end
  result = { mapped: 0, missing: 0, fields: fields.to_h { |f| [f, { equal: 0, changed: 0 }] } }
  mapping.each do |old, local|
    dest = back.fetch(kind).fetch(local)
    a, b = original.fetch(kind).fetch(old), returned.fetch(kind).fetch(dest)
    result[:mapped] += 1
    fields.each do |field|
      equal = a[field] == b[field]
      result[:fields][field][equal ? :equal : :changed] += 1
      check(equal || (kind == "member" && field == "name" &&
        (b["original_name"] == a["name"] || b["earlier_name"] == a["name"])), "Mapped field changed: #{kind}.#{field}")
    end
    if kind == "post"
      check(b["author"] == (a["author"].zero? ? 0 : back.fetch("member").fetch(refs.fetch("author").fetch(a["author"]))), "Post author mapping changed")
      check(b["topic"] == back.fetch("topic").fetch(refs.fetch("topic").fetch(a["topic"])), "Post topic mapping changed")
      check(b["forum"] == back.fetch("forum").fetch(refs.fetch("forum").fetch(a["forum"])), "Post forum mapping changed")
      local_post = Post.find(local)
      attributes = before.post_formats.attributes(a)
      check(local_post.body == attributes.fetch("body") && local_post.markup == attributes.fetch("markup"), "Post import format changed")
      check(pg_topics.fetch("post").fetch(local).fetch("body") == local_post.body, "Post export changed")
    elsif kind == "topic"
      check(b["forum"] == back.fetch("forum").fetch(refs.fetch("forum").fetch(a["forum"])), "Topic forum mapping changed")
    end
  end
  result[:extra_returned] = returned.fetch(kind).size - result[:mapped]
  stats[kind] = result
end

stats[:metadata] = {}
{ before: before, pg: pg, after: after }.each do |label, package|
  kinds = Hash.new(0)
  history = Hash.new(0)
  issues = Hash.new(0)
  package.each do |r|
    kinds[r["type"]] += 1
    history[r.dig("record", "kind")] += 1 if r["type"] == "history"
    issues[r["kind"]] += 1 if r["type"] == "issue"
  end
  stats[:metadata][label] = { kinds: kinds.sort.to_h, history: history.sort.to_h, issues: issues.sort.to_h }
end
access = Hash.new(0)
refs.fetch("forum").each do |old, local|
  dest = back.fetch("forum").fetch(local)
  a = source_records.fetch("branch").fetch(old)
  b = returned_records.fetch("branch").fetch(dest)
  access[:mapped] += 1
  access[:same_access_label] += 1 if a["access"] == b["access"]
  access[:same_description] += 1 if a["description"] == b["description"]
end
check(access[:same_access_label] == access[:mapped] && access[:same_description] == access[:mapped], "Mapped branch changed")
stats[:branch_checks] = access
format = Hash.new(0)
refs.fetch("post").each do |old, local|
  dest = back.fetch("post").fetch(local)
  a, b = source_topics.fetch("post").fetch(old), returned_topics.fetch("post").fetch(dest)
  format[:mapped] += 1
  format[:same_interpreted_mode] += 1 if before.post_formats.attributes(a)["markup"] == after.post_formats.attributes(b)["markup"]
  format[:source_render_records] += 1 if before.post_formats.rendering.key?(old)
  format[:return_render_records] += 1 if after.post_formats.rendering.key?(dest)
end
stats[:format_checks] = format

def selected(package, kind, key)
  rows = {}
  package.each { |r| rows[r.fetch(key)] = r if r["type"] == kind }
  rows
end
checks = {}
%w[post_control post_render].each do |kind|
  aa, bb = selected(before, kind, "post"), selected(after, kind, "post")
  result = { mapped: 0, equal_fields: Hash.new(0), changed_fields: Hash.new(0) }
  refs.fetch("post").each do |old, local|
    dest = back.fetch("post").fetch(local)
    a, b = aa.fetch(old), bb.fetch(dest)
    result[:mapped] += 1
    ((a.keys | b.keys) - %w[type post reply_to]).each do |field|
      result[a[field] == b[field] ? :equal_fields : :changed_fields][field] += 1
    end
  end
  check(result[:changed_fields].empty?, "Mapped #{kind} changed")
  checks[kind] = result
end
sections = {}
refs.fetch("forum").each do |old, local|
  dest = back.fetch("forum").fetch(local)
  a, b = source_records.fetch("branch").fetch(old), returned_records.fetch("branch").fetch(dest)
  previous = sections[a["section"]]
  check(!previous || previous == b["section"], "Section mapping conflict")
  sections[a["section"]] = b["section"]
end
checks[:sections] = { mapped: sections.size, same_names: sections.count { |a,b| source_records.fetch("section").fetch(a)["name"] == returned_records.fetch("section").fetch(b)["name"] },
  source_total: source_records.fetch("section").size, destination_total: returned_records.fetch("section").size }
checks[:members] = { changed_name_with_original: 0, changed_name_without_original: 0 }
refs.fetch("author").each do |old, local|
  dest = back.fetch("member").fetch(local)
  a, b = source_records.fetch("member").fetch(old), returned_records.fetch("member").fetch(dest)
  next if a["name"] == b["name"]
  checks[:members][b["original_name"] == a["name"] || b["earlier_name"] == a["name"] ? :changed_name_with_original : :changed_name_without_original] += 1
end
check(checks[:sections][:mapped] == checks[:sections][:same_names], "Mapped section changed")
check(checks[:members][:changed_name_without_original].zero?, "Missing original member name")
check(format[:same_interpreted_mode] == format[:mapped], "Mapped post format changed")
stats[:additional_checks] = checks
puts JSON.pretty_generate(stats)


