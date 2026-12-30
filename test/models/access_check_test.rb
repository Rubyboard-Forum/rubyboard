require "test_helper"

class AccessCheckTest < ActiveSupport::TestCase
  setup do
    @root = Pathname.new(Dir.mktmpdir).realpath
    @path = make_package("first")
    trial = BoardMove::Import.new(@path, source: "club")
    trial.run
    BoardMove::Import.new(@path, source: "club").run(apply: trial.approval)
  end

  teardown { FileUtils.remove_entry_secure(@root.to_s) }

  test "only the original package and source are accepted and the summary stays private" do
    assert_no_difference %w[Group.count Member.count Membership.count ImportedAccessRecord.count] do
      result = verify
      assert result[:ok]
      assert_equal({ identities: 2, records: 256, forums: 1, groups: 1, accounts: 2, memberships: 1 }, result[:checked])
      assert_equal({ rules: 251, inactive_memberships: 1, unmapped_memberships: 1, restrictions: 1 }, result[:review])
      %w[Abigail Brian Film Offence Original].each { |text| assert_not_includes result.to_json, text }
      assert_raises(BoardMove::Invalid) { BoardMove::AccessCheck.new(@path, source: "missing").run }
      assert_raises(BoardMove::Invalid) { BoardMove::AccessCheck.new(make_package("second"), source: "club").run }
    end
  end

  test "identical membership counts cannot conceal a swap or a different evidence payload" do
    group = Group.sole
    other = Member.find_by!(name: "Brian")
    group.memberships.sole.update_column(:member_id, other.id)
    evidence = ImportedAccessRecord.find_by!(position: 250)
    evidence.update!(payload: evidence.fields.merge("data" => {}).to_json)
    imported = ImportedAccessRecord.find_by!(position: 1)
    imported.update!(local_member_id: other.id)
    issues = verify.fetch(:differences)
    assert_equal 1, issues[:missing_memberships]
    assert_equal 1, issues[:additional_memberships]
    assert_equal 1, issues[:changed_links]
    assert_equal 1, issues[:changed_records]
  end

  test "missing evidence, a new forum grant and an active account cannot pass the post-import hold" do
    ImportedAccessRecord.find_by!(position: 0).destroy!
    forum = Forum.sole
    forum.update!(access_mode: "public")
    forum.forum_grants.create!(group: Group.sole, audience: "group", can_view: true)
    identity = ArchiveIdentity.find_by!(member: Member.find_by!(name: "Brian"))
    identity.update!(status: "active")
    identity.member.update!(suspended_at: nil, password: SecureRandom.hex(16), email_less_status: "active")
    issues = verify.fetch(:differences)
    %i[missing_records released_forums unexpected_grants missing_account_holds changed_accounts].each do |issue|
      assert_equal 1, issues[issue], issue.to_s
    end
    Group.sole.destroy!
    assert_equal 1, verify[:differences][:missing_groups]
  end

  private

  def verify
    result = BoardMove::AccessCheck.new(@path, source: "club").run
    assert_equal result[:differences].empty?, result[:ok]
    result
  end

  def make_package(name)
    path = @root.join(name).tap { |dir| dir.mkdir(0o700) }
    BoardMove::Package.new(path).write("phpbb33") do |out|
      BoardTransfer.new_file(out.discussions) do |file|
        discussion = BoardTransfer::Writer.new(file, "phpbb33")
        discussion.add("forum", id: 8, name: "Film")
        discussion.finish
      end
      out.add("section", id: 1, name: "Club", position: 1)
      out.add("branch", id: 8, section: 1, parent: 0, position: 1, description: "", access: "public")
      %w[Abigail Brian].each.with_index(10) do |handle, id|
        out.add("member", id: id, name: handle, time: 1.year.ago.to_i, signature: "", status: "active")
      end
      out.add("access_group", id: 4, name: "Original", table: "groups", data: {})
      [10, 11, 999].each do |id|
        out.add("access_member", table: "user_group", member: id, group: 4, active: id != 11, data: { user_pending: id == 11 ? 1 : 0 })
      end
      out.add("access_ban", table: "banlist", member: 11, active: true, data: { reason: "Offence" })
      251.times do |index|
        out.add("access_rule", table: "acl_groups", group: 4, forum: 8, data: { setting: index, label: name })
      end
    end
    path
  end
end
