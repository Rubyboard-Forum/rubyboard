# Seed only a fresh disposable test board, then perform a complete private
# RubyBoard transfer to create genuine receipt, mapping and policy evidence.
raise "Use an empty disposable test database" unless Rails.env.test? && ENV["DISPOSABLE_TEST"] == "yes" && Member.none? && Forum.none?
password = ENV.fetch("BOARD_PASS")
locale = ENV.fetch("FLOW_LOCALE", "en")
owner = Member.create!(name: "Host", email: "host@example.invalid", password: password,
  verified_at: Time.current, locale: locale, role: "owner")
alice = Member.create!(name: "Alice", email: "alice@example.invalid", password: password, verified_at: Time.current, locale: locale)
bob = Member.create!(name: "Bob", email: "bob@example.invalid", password: password, verified_at: Time.current, locale: locale)
category = Category.create!(name: "Source club")
club = Group.create!(name: "A long historical reading club")
club.members << [alice, bob]
writers = Group.create!(name: "Writers")
writers.members << bob
parent = category.forums.create!(name: "Original club stories and historical discussions", access_mode: "groups")
parent.forum_grants.create!(audience: "group", group: club, can_view: true, can_read: true, can_reply: true)
parent.start_topic(alice, "Old stories", "Historical writing")
child = category.forums.create!(name: "Private writers room", parent: parent, access_mode: "groups")
child.forum_grants.create!(audience: "group", group: writers, can_view: true, can_read: true, can_reply: true)
child.start_topic(bob, "Old member work", "More historical writing")
category.forums.create!(name: "Original public notice", access_mode: "public")
source = "river"
Dir.mktmpdir("group-rehearsal-") do |dir|
  BoardMove::Export.run(dir)
  trial = BoardMove::Import.new(dir, source: source)
  trial.run
  BoardMove::Import.new(dir, source: source).run(apply: trial.approval)
end
claim = lambda do |member|
  ref = ImportReference.find_by!(source: source, kind: "author", original_id: member.id)
  identity = ArchiveIdentity.find_by!(member_id: ref.local_id)
  ArchiveIdentity.claim!(identity.issue!(owner, password), password, password)
end
readers = [claim.call(alice), claim.call(bob)]
plan = ImportedGroupAccessRehearsal.new(source)
raise "Unexpected proof status" unless plan.entries.map(&:status) == [:ready, :parent_pending, :source_mode]
paths = Rails.application.routes.url_helpers
puts({ source: source, owner: owner.name, readers: readers.map(&:name), review: paths.admin_import_access_rehearsal_path(source),
  original_parent: parent.id, original_child: child.id, local_parent: plan.entries.first.forum.id, local_child: plan.entries.second.forum.id }.to_json)
