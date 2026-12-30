# A private MyBB package with five ordinary reader rights and one denied
# board. Use a disposable test database. Nothing is sent to the source.
module AccessComparisonFixture
  RIGHTS = %w[canview canviewthreads canpostthreads canpostreplys caneditposts].freeze

  def self.load(directory, owner:, password:, count: 3)
    raise "Use a fresh test source" unless Rails.env.test? && !MoveReceipt.exists?(source: "lake")
    ids = (21...(21 + count)).to_a
    BoardMove::Package.new(directory).write("mybb18") do |out|
      BoardTransfer.new_file(out.discussions) do |file|
        writer = BoardTransfer::Writer.new(file, "mybb18")
        ids.each do |id|
          writer.add("forum", id: id, name: id == 21 ? "Club records" : "Workshop #{id}")
          writer.add("topic", id: id, title: "Work in progress", pinned: false, locked: false)
          writer.add("post", id: id, author: 11, name: "Chris", time: 1_500_000_100, body: "Our first board")
        end
        writer.finish
      end
      out.add("section", id: 1, name: "Earlier", position: 1)
      ids.each do |id|
        out.add("branch", id: id, section: 1, parent: 0, position: id, description: "", access: "staff")
      end
      { 11 => "Chris", 12 => "Alex" }.each do |id, name|
        out.add("member", id: id, name: name, time: 1_500_000_000, signature: "", status: "active")
      end
      counts = { usergroups: 2, users: 2, forums: count, forumpermissions: 2, moderators: 0, banned: 0, banfilters: 0, settings: 300 }
      counts.each { |table, total| out.add("table", table: table.to_s, rows: total) }
      %w[boardclosed forcelogin emailkeep].each do |key|
        out.add("access_rule", table: "settings", member: 0, forum: 0, group: 0, data: { name: key, value: "0" })
      end
      ids.each do |id|
        out.add("access_rule", table: "forums", member: 0, forum: id, group: 0,
          data: { fid: id, pid: 0, parentlist: id.to_s, type: "f", active: 1, open: 1, is_redirect: 0, password_required: id == 23 ? 1 : 0 })
      end
      [1, 2].each do |id|
        data = RIGHTS.to_h { |right| [right, id == 2 || %w[canview canviewthreads].include?(right) ? 1 : 0] }
        data.merge!(gid: id, isbannedgroup: 0, cancp: 0, canmodcp: 0, issupermod: 0, maxposts: 0, edittimelimit: 0,
          canviewboardclosed: 0, modthreads: 0, modposts: 0, mod_edit_posts: 0, description: "Private group detail")
        out.add("access_group", table: "usergroups", id: id, name: "Group #{id}", data: data)
        denied = RIGHTS.index_with(0).merge(pid: id, gid: id, fid: 21, canonlyviewownthreads: 0, canonlyreplyownthreads: 0)
        out.add("access_rule", table: "forumpermissions", member: 0, forum: 21, group: id, data: denied)
      end
      [11, 12].each do |id|
        out.add("access_member", table: "users", member: id, group: 2, active: true, data: { uid: id, usergroup: 2,
          additionalgroups: "", displaygroup: 0, moderateposts: 0, moderationtime: 0, suspendposting: 0, suspensiontime: 0, coppauser: 0 })
      end
    end
    trial = BoardMove::Import.new(directory, source: "lake")
    trial.run
    BoardMove::StagedImport.new(directory, source: "lake").resume!(apply: trial.approval, batch_size: 4)
    reference = ImportReference.find_by!(source: "lake", kind: "author", original_id: 11)
    identity = ArchiveIdentity.find_by!(member_id: reference.local_id)
    reader = ArchiveIdentity.claim!(identity.issue!(owner, password), password, password)
    # Deliberately different local setting so the owner can spot a wider audience.
    local = ImportReference.find_by!(source: "lake", kind: "forum", original_id: 21)
    Forum.find(local.local_id).update!(access_mode: "public")
    reader
  end
end
