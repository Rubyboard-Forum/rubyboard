require "test_helper"

class ImportedGroupAccessRehearsalTest < ActionDispatch::IntegrationTest
  setup do
    @root = Pathname.new(Dir.mktmpdir("group-rehearsal-")).realpath
    @previous_key = ENV.delete("HISTORY_KEY_FILE")
    @owner = create_member(name: "Host", role: "owner")
    @alice = create_member(name: "Alice")
    @bob = create_member(name: "Bob")
    @outsider = create_member(name: "Outside")
    @staff_reader = create_member(name: "Moderator")
    @banned_reader = create_member(name: "BannedReader")
    category = Category.create!(name: "Source club")
    @club = Group.create!(name: "Club readers")
    @club.members << [@alice, @bob]
    @writers = Group.create!(name: "Writers")
    @writers.members << @bob
    staff = Group.create!(name: "Moderators")
    staff.members << @staff_reader
    banned = Group.create!(name: "Banned group")
    banned.members << @banned_reader
    @parent = category.forums.create!(name: "Club stories", access_mode: "groups")
    @parent.forum_grants.create!(audience: "group", group: @club, can_view: true, can_read: true, can_reply: true)
    @parent.start_topic(@alice, "Old stories", "Historical writing")
    @child = category.forums.create!(name: "Writers room", parent: @parent, access_mode: "groups")
    @child.forum_grants.create!(audience: "group", group: @writers, can_view: true, can_read: true,
      can_create_topic: true, can_reply: true, can_edit: true)
    @child.start_topic(@bob, "Old member work", "More historical writing")
    @public = category.forums.create!(name: "Public notice", access_mode: "public")
    @mod = category.forums.create!(name: "Staff group", access_mode: "groups")
    @mod.forum_grants.create!(audience: "group", group: staff, can_view: true, can_read: true, can_moderate: true)
    @banned = category.forums.create!(name: "Restricted member", access_mode: "groups")
    @banned.forum_grants.create!(audience: "group", group: banned, can_view: true, can_read: true, can_reply: true)
    target = @banned.start_topic(@banned_reader, "Old report", "Old writing").posts.sole
    ForumBan.impose!(actor: @owner, post: target, duration: "ban", confirm_name: @banned_reader.name,
      revision: ForumBan.revision(target), reason: "Synthetic historical restriction")
    BoardMove::Export.run(@root)
    trial = BoardMove::Import.new(@root, source: "river")
    trial.run
    BoardMove::Import.new(@root, source: "river").run(apply: trial.approval)
    @path = admin_import_access_rehearsal_path("river")
    @preview = admin_preview_import_access_rehearsal_path("river")
  end

  teardown do
    ENV["HISTORY_KEY_FILE"] = @previous_key
    FileUtils.remove_entry_secure(@root.to_s)
  end

  test "real move starts held, verifies claims first and explicitly applies exact group-only forums parent first" do
    parent = destination(@parent)
    child = destination(@child)
    initial = plan
    assert_nil initial.hold
    assert_equal :unclaimed_members, status(initial, @parent)
    assert_equal :unclaimed_members, status(initial, @child)
    assert_equal :source_mode, status(initial, @public)
    assert_equal :moderation, status(initial, @mod)
    assert_equal :source_restriction, status(initial, @banned)
    assert_equal "staff", parent.access_mode
    assert_empty parent.forum_grants
    alice = claim(@alice)
    bob = claim(@bob)
    current = plan
    assert_equal :ready, status(current, @parent)
    assert_equal :parent_pending, status(current, @child)
    get @path
    assert_redirected_to new_session_path
    sign_in(@staff_reader)
    get @path
    assert_response :forbidden
    post @preview, params: { forums: [@parent.id] }
    assert_response :forbidden
    delete session_path
    sign_in(@owner)
    get admin_import_access_path("river")
    assert_select "a[href=?]", @path
    get @path
    assert_response :success
    assert_select "input[name='forums[]'][value=?]", @parent.id.to_s
    assert_select "input[name='forums[]'][value=?]", @child.id.to_s, count: 0
    assert_includes response.body, "Original account or forum restriction requires review"
    refute_includes response.body, "Synthetic historical restriction"
    token = preview(@parent)
    assert_empty parent.reload.forum_grants
    assert_equal "staff", parent.access_mode
    post @path, params: { approval: token }
    assert_redirected_to @path
    assert_equal "staff", parent.reload.access_mode
    evidence = ImportedAccessRecord.where(source: "river").order(:position).map(&:payload)
    post @path, params: { approval: token, confirmed: "1" }
    assert_response :see_other
    assert_equal "groups", parent.reload.access_mode
    assert_equal "staff", child.reload.access_mode
    grant = parent.forum_grants.sole
    assert_equal imported_group(@club), grant.group
    assert_equal [true, true, false, true, false, false], grant.values_at(*ImportedGroupAccessRehearsal::RIGHTS)
    assert_equal evidence, ImportedAccessRecord.where(source: "river").order(:position).map(&:payload)
    assert_rights alice, parent, %i[view read reply]
    assert_rights bob, parent, %i[view read reply]
    [nil, @outsider, @alice].each { |member| assert_rights member, parent, [] }
    assert_rights bob, child, []
    assert_equal :already, status(plan, @parent)
    assert_equal :ready, status(plan, @child)
    assert_equal "staff", destination(@public).access_mode
    assert_equal "staff", destination(@mod).access_mode
    assert_equal "staff", destination(@banned).access_mode
    assert_no_difference "ForumGrant.count" do
      post @path, params: { approval: token, confirmed: "1" }
      assert_response :see_other
    end
    token = preview(@child)
    post @path, params: { approval: token, confirmed: "1" }
    assert_response :see_other
    assert_equal "groups", child.reload.access_mode
    grant = child.forum_grants.sole
    assert_equal [true, true, true, true, true, false], grant.values_at(*ImportedGroupAccessRehearsal::RIGHTS)
    assert_rights bob, child, %i[view read reply]
    assert_rights alice, child, []
    assert_rights @outsider, child, []
    assert_rights nil, child, []
  end

  test "extra membership, local changes and stale signed previews do not open access" do
    claim(@alice)
    claim(@bob)
    parent = destination(@parent)
    sign_in(@owner)
    token = preview(@parent)
    imported_group(@club).members << @outsider
    assert_equal :membership_changed, status(plan, @parent)
    post @path, params: { approval: token, confirmed: "1" }
    assert_response :see_other
    assert_equal "staff", parent.reload.access_mode
    assert_empty parent.forum_grants
    imported_group(@club).members.delete(@outsider)
    token = preview(@parent)
    parent.forum_grants.create!(audience: "group", group: imported_group(@club), can_view: true, can_read: true)
    assert_equal :destination_conflict, status(plan, @parent)
    post @path, params: { approval: token, confirmed: "1" }
    assert_response :see_other
    assert_equal "staff", parent.reload.access_mode
    assert_equal 1, parent.forum_grants.count
    assert_equal false, parent.forum_grants.sole.can_reply
    parent.forum_grants.delete_all
    token = preview(@parent)
    foreign = parent.category.forums.create!(parent: parent, name: "Foreign branch", access_mode: "inherit")
    assert_equal :descendant_scope, status(plan, @parent)
    post @path, params: { approval: token, confirmed: "1" }
    assert_response :see_other
    assert_equal "staff", parent.reload.access_mode
    foreign.destroy!
    destination(@child).update!(access_mode: "inherit")
    assert_equal :descendant_scope, status(plan, @parent)
    assert_empty parent.forum_grants
  end

  test "incomplete evidence, foreign engines and forged selected forums are held" do
    claim(@alice)
    claim(@bob)
    assert_equal :ready, status(plan, @parent)
    sign_in(@owner)
    [ [@public.id], [@child.id], [@parent.id, @mod.id], [999_999], [@parent.id, @parent.id] ].each do |ids|
      post @preview, params: { forums: ids }
      assert_response :see_other
    end
    assert_equal "staff", destination(@parent).access_mode
    receipt = MoveReceipt.find_by!(source: "river")
    receipt.update!(engine: "mybb18")
    get @path
    assert_response :success
    assert_includes response.body, "not a verified full-board RubyBoard transfer"
    assert_select "input[name='forums[]']", count: 0
    receipt.update!(engine: "rubyboard")
    ImportedAccessRecord.where(source: "river", kind: "access_member").first.destroy!
    assert_equal :incomplete, plan.hold
    get @path
    assert_response :success
    assert_select "input[name='forums[]']", count: 0
  end

  test "Spanish owners review complete mappings and explicitly confirm only eligible groups" do
    claim(@alice)
    claim(@bob)
    @owner.update!(locale: "es-ES")
    sign_in(@owner)
    get @path
    assert_response :success
    assert_select "h1", "Ensayar el acceso de grupos importados"
    assert_select "article", /Disponible para vista previa/
    token = preview(@parent)
    assert_select "input[type=submit][value='Aplicar el acceso de grupos revisado']"
    assert_select "input[name=confirmed][required]"
    post @path, params: { approval: token, confirmed: "1" }
    assert_response :see_other
    assert_equal "groups", destination(@parent).access_mode
  end

  private

  def plan = ImportedGroupAccessRehearsal.new("river")
  def status(plan, source) = plan.entries.find { |entry| entry.source_id == source.id }.status
  def destination(forum) = Forum.find(ImportReference.find_by!(source: "river", kind: "forum", original_id: forum.id).local_id)
  def imported_group(group) = Group.find(ImportReference.find_by!(source: "river", kind: "group", original_id: group.id).local_id)

  def claim(member)
    ref = ImportReference.find_by!(source: "river", kind: "author", original_id: member.id)
    identity = ArchiveIdentity.find_by!(member_id: ref.local_id)
    code = identity.issue!(@owner, "correct horse battery staple")
    ArchiveIdentity.claim!(code, "new-verified-account-password", "new-verified-account-password")
  end

  def preview(forum)
    post @preview, params: { forums: [forum.id] }
    assert_response :success
    assert_select "input[name=approval]" do |elements|
      return elements.first["value"]
    end
  end

  def assert_rights(member, forum, expected)
    policy = ForumAccess.new(member)
    assert_equal expected, ForumAccess::ACTIONS.select { |action| policy.allowed?(forum, action) }
  end
end
