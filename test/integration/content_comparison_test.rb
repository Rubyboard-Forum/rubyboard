require "test_helper"
require "open3"

class ContentComparisonTest < ActiveSupport::TestCase
  setup do
    @root = Pathname.new(Dir.mktmpdir("content-comparison-")).realpath
    @original = write_package
  end

  teardown do
    FileUtils.remove_entry_secure(@root.to_s)
  end

  test "the command requires a stopped copy and accepts changed IDs" do
    other = write_package(offset: 70)
    out, err, status = command(other, offline: nil)
    refute status.success?
    assert_includes err, "OFFLINE_COPY=yes"
    assert_empty out
    out, err, status = command(other)
    assert status.success?, err
    result = JSON.parse(out)
    assert result.fetch("exact_content")
    assert_equal 3, result.dig("comparisons", "post", "matched")
    assert_equal 2, result.dig("comparisons", "letter", "matched")
    assert_equal 1, result.dig("comparisons", "mail_file", "matched")
    assert_equal 1, result.dig("comparisons", "alert_settings", "matched")
    assert_equal 1, result.dig("comparisons", "forum_watch", "matched")
    ["Workshop", "msg_mention", "Sensitive text", "Other member", "Notes.txt", Digest::SHA256.hexdigest("Private bytes")].each do |private_value|
      refute_includes out, private_value
    end
  end

  test "private contact and original handle changes are counted without publishing the values" do
    fields = { email: "private@example.test", original_name: "Márta López", earlier_name: "Private alias" }
    before = write_package(details: fields)
    other = write_package(offset: 10, details: fields)
    exact = BoardMove::ContentComparison.compare(before, other)
    assert exact[:exact_content]
    %w[member_email original_name earlier_name].each { |kind| assert_equal 1, exact.dig(:comparisons, kind, :matched) }

    changes = { email: "other@example.test", original_name: "Different", earlier_name: "Older name" }
    result = BoardMove::ContentComparison.compare(before, write_package(details: changes))
    refute result[:exact_content]
    %w[member_email original_name earlier_name].each do |kind|
      assert_equal({ matched: 0, missing: 1, added: 1 }, result.dig(:comparisons, kind))
    end
    (fields.values + changes.values).each { |s| refute_includes result.to_json, s }
    placeholder = write_package(details: { email: "rb-0123456789ab-8@example.invalid" })
    assert BoardMove::ContentComparison.compare(@original, placeholder)[:exact_content]
  end

  test "an extra copy of a different post does not compensate for a missing duplicate" do
    out, err, status = command(write_package(bodies: ["One", "Two", "Two"]))
    assert_empty err
    assert_equal 1, status.exitstatus
    result = JSON.parse(out)
    refute result.fetch("exact_content")
    assert_equal({ "matched" => 2, "missing" => 1, "added" => 1 }, result.dig("comparisons", "post"))
    assert_equal 1, result.dig("comparisons", "attachment", "matched")
  end

  test "changing delivery, file ownership or bytes changes the comparison even at equal totals" do
    { { blind: false } => "letter", { recipient: 4 } => "letter", { mail: 12 } => "mail_file",
      { post: 9 } => "attachment", { bytes: "Changed bytes" } => "mail_file",
      { watcher: 4 } => "forum_watch", { mention: false } => "alert_settings",
      { transport: 1 } => "alert_settings", { settings_owner: 4 } => "alert_settings",
      { subject: "Alternate heading" } => "post", { subject: "" } => "post",
      { posted_by: 3 } => "post", { flagged: true } => "topic" }.each do |change, kind|
      result = BoardMove::ContentComparison.compare(@original, write_package(**change))
      refute result.fetch(:exact_content), kind
      assert_equal result.dig(:before, :record_counts), result.dig(:after, :record_counts)
      assert_operator result.dig(:comparisons, kind, :missing), :>, 0
    end
  end

  test "read time and each forwarding action follow their own delivery" do
    original = { read: true, read_at: 95, forwarded_message: true }
    before = write_package(filed: 11, received: original)
    after = write_package(offset: 100, filed: 11, received: original)
    assert BoardMove::ContentComparison.compare(before, after)[:exact_content]

    [{ read: true, read_at: 96, forwarded_message: true }, original.except(:read_at),
      { read: true, read_at: 95, forwarded: true }, { read: true, read_at: 95, replied: true }].each do |copy|
      changed = BoardMove::ContentComparison.compare(before, write_package(filed: 11, received: copy))
      refute changed[:exact_content]
      assert_equal 2, changed.dig(:comparisons, "letter", :matched)
      missing = original[:read_at] == copy[:read_at] ? "mail_delivery" : "mail_read_time"
      assert_equal 1, changed.dig(:comparisons, missing, :missing)
    end
  end

  test "important marks and timed actions follow the correct owner side" do
    status = { important: true, action: "replied", action_at: 95 }
    before = write_package(filed: 11, received: { replied: true, state: status })
    same = write_package(filed: 11, offset: 75, received: { replied: true, state: status })
    assert BoardMove::ContentComparison.compare(before, same)[:exact_content]
    [status.except(:important), status.merge(action_at: 97)].each do |changed|
      after = write_package(filed: 11, received: { replied: true, state: changed })
      comparison = BoardMove::ContentComparison.compare(before, after)
      assert_equal 1, comparison.dig(:comparisons, "mail_state", :missing)
      assert_equal 1, comparison.dig(:comparisons, "mail_delivery", :matched)
    end
    after = write_package(filed: 11, received: { replied: true }, sent_state: status)
    comparison = BoardMove::ContentComparison.compare(before, after)
    assert_equal 1, comparison.dig(:comparisons, "mail_state", :missing)
  end

  test "filing follows each copy, including the inbox flag and sender side" do
    labels = %w[Proofs Prints]
    before = write_package(filed: 11, sent: labels, received: { labels: labels, inbox: false })
    same = write_package(filed: 11, sent: labels.reverse, received: { labels: labels.reverse, inbox: false }, offset: 70)
    result = BoardMove::ContentComparison.compare(before, same)
    assert result[:exact_content]
    assert_equal 2, result.dig(:comparisons, "mail_filing", :matched)
    refute_includes JSON.generate(result), "Proofs"

    [
      { filed: 11, sent: labels, received: { labels: labels } },
      { filed: 11, sent: labels, received: { labels: ["Prints"], inbox: false } },
      { filed: 11, received: { labels: labels, inbox: false } },
      { filed: 12, sent: labels, received: { labels: labels, inbox: false } }
    ].each do |changes|
      changed = BoardMove::ContentComparison.compare(before, write_package(**changes))
      refute changed[:exact_content]
      assert_equal 2, changed.dig(:comparisons, "letter", :matched)
      assert_equal changes[:filed] == 11 ? 1 : 2, changed.dig(:comparisons, "mail_filing", :missing)
    end
  end

  test "inert letter details follow the right letter without disclosing original values" do
    fields = { "message_edit_reason" => "Private correction", "message_edit_user" => 41, "icon_id" => 7 }
    details = { "engine" => "phpbb33", "fields" => fields }
    before = write_package(filed: 11, mail_details: details)
    same = write_package(offset: 23, filed: 11, mail_details: details.merge("fields" => fields.to_a.reverse.to_h))
    exact = BoardMove::ContentComparison.compare(before, same)
    assert exact[:exact_content]
    assert_equal 1, exact.dig(:comparisons, "mail_details", :matched)
    [write_package(filed: 12, mail_details: details),
      write_package(filed: 11, mail_details: details.merge("engine" => "phpbb32")),
      write_package(filed: 11, mail_details: details.merge("fields" => fields.merge("icon_id" => 8))),
      write_package].each do |after|
      result = BoardMove::ContentComparison.compare(before, after)
      refute result[:exact_content]
      assert_equal 2, result.dig(:comparisons, "letter", :matched)
      assert_equal 1, result.dig(:comparisons, "mail_details", :missing)
      refute_includes result.to_s, "Private correction"
    end
  end

  test "draft replies follow their letter across ID changes, even when two mail tables share the same ID" do
    linked = write_package(reply: "message")
    shifted = write_package(reply: "message", offset: 100)
    assert BoardMove::ContentComparison.compare(linked, shifted).fetch(:exact_content)
    changed = BoardMove::ContentComparison.compare(linked, write_package(reply: "mail_item"))
    refute changed.fetch(:exact_content)
    assert_equal 1, changed.dig(:comparisons, "mail_draft_reply", :missing)
    assert_equal 1, changed.dig(:comparisons, "mail_draft", :matched)
  end

  test "a missing parent or an invalid media file stops the comparison" do
    assert_raises(BoardMove::Invalid) { BoardMove::ContentComparison.compare(@original, write_package(mail: 90)) }
    after = write_package
    after.join(Digest::SHA256.hexdigest("Private bytes")).binwrite("replacement")
    assert_raises(BoardMove::Invalid) { BoardMove::ContentComparison.compare(@original, after) }
  end

  test "changing a draft editor or a private upload time is a difference" do
    baseline = write_package(draft: "plain")
    shifted = write_package(offset: 10, draft: "plain")
    assert BoardMove::ContentComparison.compare(baseline, shifted).fetch(:exact_content)
    { "draft" => { draft: "bbcode" }, "draft_file" => { draft: "plain", file_time: 102 } }.each do |kind, change|
      result = BoardMove::ContentComparison.compare(baseline, write_package(**change))
      assert_equal({ matched: 0, missing: 1, added: 1 }, result.dig(:comparisons, kind))
    end
  end

  test "identical names still distinguish opening posts, inline pictures and group deliveries" do
    baseline = repeated_names
    assert BoardMove::ContentComparison.compare(baseline, repeated_names).fetch(:exact_content)
    { "post" => %w[post post_format], "image" => %w[file_downloads image],
      "mail_file" => %w[file_downloads mail_file], "counts" => %w[file_downloads] }.each do |change, expected|
      result = BoardMove::ContentComparison.compare(baseline, repeated_names(change))
      assert_equal result.dig(:before, :record_counts), result.dig(:after, :record_counts)
      assert_equal expected, result.fetch(:comparisons).filter_map { |kind, r| kind if r[:missing].positive? }
    end
  end

  test "original source file metadata is counted separately and tied to verified files" do
    first = { "filename"=>"Private original A.pdf", "uploaded"=>1_700_000_000, "comment"=>"Earlier <caption>" }
    second = { "filename"=>"Private original B.pdf", "uploaded"=>0, "comment"=>"" }
    photo = { "filename"=>"Original private photo.png", "comment"=>"Original image comment" }
    baseline = source_files_package([first,second,photo])
    shifted = source_files_package([first.to_a.reverse.to_h,second,photo],offset:100)
    result = BoardMove::ContentComparison.compare(baseline,shifted)
    assert result[:exact_content]
    assert_equal({ matched: 3, missing: 0, added: 0 }, result.dig(:comparisons, "source_files"))
    assert_equal 2, result.dig(:comparisons, "attachment", :matched)
    assert_equal 1, result.dig(:comparisons, "image", :matched)
    [first, second, photo].each { |file| file.values.grep(String).reject(&:empty?).each { |value| refute_includes result.to_json, value } }

    changes = { [first,first,photo] => { matched: 2, missing: 1, added: 1 },
      [first,second.merge("uploaded"=>2),photo] => { matched: 2, missing: 1, added: 1 },
      [first,nil,photo] => { matched: 2, missing: 1, added: 0 },
      [photo,second,first] => { matched: 1, missing: 2, added: 2 } }
    changes.each do |metadata, expected|
      report = BoardMove::ContentComparison.compare(baseline,source_files_package(metadata))
      refute report[:exact_content]
      assert_equal expected, report.dig(:comparisons,"source_files")
      assert_equal 2, report.dig(:comparisons,"attachment",:matched)
      assert_equal 1, report.dig(:comparisons,"image",:matched)
    end
    legacy = source_files_package([nil,nil,nil])
    same_legacy = BoardMove::ContentComparison.compare(legacy,source_files_package([nil,nil,nil],offset:2))
    assert same_legacy[:exact_content]
    refute same_legacy.fetch(:comparisons).key?("source_files")
    added = BoardMove::ContentComparison.compare(legacy, baseline)
    refute added[:exact_content]
    assert_equal({ matched: 0, missing: 0, added: 3 }, added.dig(:comparisons,"source_files"))
  end

  test "comparison refuses invalid or misplaced source metadata without exposing values" do
    baseline = source_files_package([nil,nil,nil])
    [{ "filename"=>"" }, { "comment"=>"private\0value" }, { "uploaded"=>"10" }, {}, { "unrecognised"=>"private value" }].each do |bad|
      error = assert_raises(BoardMove::Invalid) do
        BoardMove::ContentComparison.compare(baseline,source_files_package([bad,nil,nil]))
      end
      refute_includes error.message, "private value"
    end
    assert_raises(BoardMove::Invalid) do
      BoardMove::ContentComparison.compare(baseline,source_files_package([nil,nil,nil],avatar_metadata:{ "comment"=>"Unexpected" }))
    end
  end

  test "matching forum titles stay tied to category, sibling order, opening post and poll time" do
    original = tree
    assert BoardMove::ContentComparison.compare(original, tree(offset: 100)).fetch(:exact_content)
    { move_topic: "post", move_board: "branch", rename: "section", reorder: "branch",
      description: "branch", poll_time: "poll" }.each do |change, kind|
      result = BoardMove::ContentComparison.compare(original, tree(change))
      refute result.fetch(:exact_content), change
      assert_operator result.dig(:comparisons, kind, :missing), :>, 0
    end
    assert_raises(BoardMove::Invalid) { BoardMove::ContentComparison.compare(original, tree(:cycle)) }
  end

  private

  def source_files_package(metadata, offset: 0, avatar_metadata: nil)
    directory = @root.join(SecureRandom.hex(8)).tap { |path| path.mkdir(0o700) }
    BoardMove::Package.new(directory).write("rubyboard") do |out|
      BoardTransfer.new_file(out.discussions) do |file|
        writer = BoardTransfer::Writer.new(file,"rubyboard")
        writer.add("forum",id:1+offset,name:"Gallery")
        writer.add("topic",id:2+offset,title:"Images",pinned:false,locked:false)
        writer.add("post",id:3+offset,author:4+offset,name:"Member",time:80,body:"A post")
        writer.finish
      end
      out.add("member",id:4+offset,name:"Member",time:30)
      metadata.first(2).each_with_index do |file,index|
        values = file.nil? ? {} : { source_file: file }
        out.image("attachment","Identical bytes",id:10+index+offset,post:3+offset,name:"Display.pdf",released:false,**values)
      end
      values = metadata.last.nil? ? {} : { source_file: metadata.last }
      out.image("image","Synthetic image bytes",id:12+offset,post:3+offset,alt:"Public caption",**values)
      out.image("avatar","Synthetic avatar bytes",member:4+offset,source_file:avatar_metadata) if avatar_metadata
    end
    directory
  end

  def tree(change = nil, offset: 0)
    directory = @root.join(SecureRandom.hex(8)).tap { |path| path.mkdir(0o700) }
    BoardMove::Package.new(directory).write("rubyboard") do |out|
      BoardTransfer.new_file(out.discussions) do |file|
        writer = BoardTransfer::Writer.new(file, "rubyboard")
        [3, 4, 1, 2, 5].each do |id|
          writer.add("forum", id: id + offset, name: id == 5 ? "Trips" : "Clubs")
          next unless id == (change == :move_topic ? 4 : 3)
          writer.add("topic", id: 8, title: "Advice", pinned: false, locked: false)
          writer.add("post", id: 9, author: 0, name: "Reader", body: "Indoors?", time: 70)
        end
        writer.finish
      end
      out.add("section", id: 6 + offset, name: change == :rename ? "East" : "North", position: 1 + offset)
      out.add("section", id: 7 + offset, name: "South", position: 5 + offset)
      [1, 2, 3, 4, 5].each do |id|
        section = id.even? || (change == :move_board && id == 3) ? 7 : 6
        parent = id <= 2 ? 0 : section - 5 + offset
        parent = id + offset if change == :cycle && id == 3
        out.add("branch", id: id + offset, section: section + offset, parent: parent,
          position: change == :reorder && id == 5 ? 2 : id + offset,
          description: change == :description && id == 3 ? "Updated" : "", access: "staff")
      end
      out.add("poll", topic: 8, time: change == :poll_time ? 81 : 80, question: "When?",
        options: ["Now", "Later"], counts: [0, 0], max_choices: 1)
    end
    directory
  end

  def repeated_names(change = nil)
    directory = @root.join(SecureRandom.hex(8)).tap { |path| path.mkdir(0o700) }
    marker = "{{photo:1}}\n{{photo:2}}"
    BoardMove::Package.new(directory).write("rubyboard") do |out|
      BoardTransfer.new_file(out.discussions) do |file|
        writer = BoardTransfer::Writer.new(file, "rubyboard")
        writer.add("forum", id: 1, name: "Club")
        [1, 2].each do |id|
          writer.add("topic", id: id, title: "Advice", pinned: false, locked: false)
          writer.add("post", id: id, author: 1, name: "Host", body: id == 1 ? marker : "Another question", time: 70)
          if id == (change == "post" ? 2 : 1)
            writer.add("post", id: 3, author: 1, name: "Host", body: "Same answer", time: 71)
          end
        end
        writer.finish
      end
      out.image("mail_file", "Private bytes", id: 1, mail: change == "mail_file" ? 2 : 1, name: "Notes.txt", released: false)
      out.add("member", id: 1, name: "Host", time: 30)
      [1, 2].each do |id|
        out.image("image", "Photo #{change == 'image' ? 3 - id : id}", id: id, post: 1, alt: "",
          downloads: change == "counts" ? 3 - id : id)
        out.add("inline_photo", post: 1, image: id, line: id, body_sha256: Digest::SHA256.hexdigest(marker))
        out.add("mail_item", id: id, sender: 1, time: 90, sent: true, body: "Same letter", recipients: [],
          groups: [{ name: "Group #{id}", blind: true, retired: true }])
      end
    end
    directory
  end

  def command(after, offline: "yes")
    Open3.capture3({ "OFFLINE_COPY" => offline }, Gem.ruby, Rails.root.join("bin/forum-move").to_s,
      "compare-content", @original.to_s, after.to_s)
  end

  def write_package(offset: 0, bodies: %w[One One Two], mail: 11, post: 7, bytes: "Private bytes",
                    watcher: 2, mention: true, settings_owner: 2, transport: 3, draft: nil, file_time: 101,
                    blind: true, recipient: 3, posted_by: 2, flagged: false, subject: nil, reply: nil,
                    filed: nil, sent: nil, received: {}, sent_state: nil, details: {}, mail_details: nil)
    directory = @root.join(SecureRandom.hex(8)).tap { |path| path.mkdir(0o700) }
    BoardMove::Package.new(directory).write("rubyboard") do |out|
      BoardTransfer.new_file(out.discussions) do |file|
        writer = BoardTransfer::Writer.new(file, "rubyboard")
        writer.add("forum", id: 1 + offset, name: "Workshop")
        writer.add("topic", id: 6 + offset, title: "Advice", pinned: flagged, locked: false)
        bodies.each_with_index do |body, i|
          writer.add("post", id: 7 + offset + i, author: posted_by + offset, name: "Robin", body: body, time: 80,
            **(i == 1 && subject ? { subject: subject } : {}))
        end
        writer.finish
      end
      ["Robin", "Other member", "Third member"].each_with_index do |name, i|
        out.add("member", id: 2 + i + offset, name: name, time: 30, **(i.zero? ? details : {}))
      end
      out.add("preference", kind: "watch", member: watcher + offset, forum: 1 + offset)
      out.add("display", member: settings_owner + offset, settings: { "engine" => "rubyboard",
        "alerts" => { "engine" => "smf21", "rules" => { "msg_mention" => transport }, "mention" => mention } })
      if draft
        out.add("draft", id: 8 + offset, member: 2 + offset, time: 100, forum: 1 + offset, topic: 0,
          markup: draft, body: "[b]Instructions[/b]", subject: "Notes")
        out.image("draft_file", "Unfinished", id: 19 + offset, draft: 8 + offset, name: "Notes.txt",
          time: file_time, released: false)
      end
      if reply
        out.add("mail_draft", id: 8 + offset, member: 3 + offset, time: 100, body: "Reply", subject: "",
          to: [2 + offset], bcc: [], reply_type: reply, reply: 11 + offset)
        out.add("message", id: 11 + offset, sender: 2 + offset, recipient: 3 + offset, time: 90, body: "Other letter", read: true)
      end
      [11, 12].each do |id|
        copy = { member: recipient + offset, kept: true, read: false, blind: blind }
        copy.merge!(received) if filed == id
        extras = filed == id && sent ? { sent_labels: sent } : {}
        extras[:details] = mail_details if filed == id && mail_details
        extras[:sent_state] = sent_state if filed == id && sent_state
        out.add("mail_item", id: id + offset, sender: 2 + offset, time: 90, sent: true,
          body: "Sensitive text #{id}", recipients: [copy], **extras)
      end
      out.image("attachment", "Public bytes", id: 8 + offset, post: post + offset, name: "Copy.txt")
      out.image("mail_file", bytes, id: 9 + offset, mail: mail + offset, name: "Notes.txt", released: false)
    end
    directory
  end
end
