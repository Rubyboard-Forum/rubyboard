require "test_helper"
require "open3"

class MoveSummaryTest < ActionDispatch::IntegrationTest
  setup do
    @root = Pathname.new(Dir.mktmpdir("move-summary")).realpath
    @owner = create_member(name: "Host", role: "owner")
  end

  teardown { FileUtils.remove_entry_secure(@root) }

  test "each planning summary precedes the controls and is also in the download" do
    sign_in @owner
    versions = { "phpbb33" => ["custom BBCode", "primary groups"],
      "smf21" => ["confidential polls", "no allowed groups"], "mybb18" => ["notepads", "group 7"] }
    versions.each do |engine, notes|
      %w[in out].each_with_index do |direction, index|
        route = { engine: engine, direction: direction, keep: ["post_files"] }
        get guide_admin_transfer_path(**route)
        assert_response :ok
        assert_select "#move-plan .move-brief", text: /#{notes[index]}/
        assert_select ".move-brief a[href=?]", fields_admin_transfer_path(profile: engine)
        assert_select "#move-options details[open]", count: 0
        assert_select ".move-step[open]", count: 1
        assert_select "#keep_post_files[checked]"
        assert_operator response.body.index("move-brief"), :<, response.body.index("move-options")
        get guide_admin_transfer_path(**route, format: :txt)
        assert_includes response.body, notes[index]
        assert_includes response.body, 'bin/forum-move summary "$DIRECTORY"'
        assert_equal direction == "in", response.body.include?("board:compare_readers")
      end
    end
  end

  test "Spanish owners can plan both ways and still get the approved commands" do
    @owner.update!(locale: "es-ES")
    sign_in @owner
    BoardMove::ENGINES.product(%w[in out]).each do |engine, direction|
      route = { engine: engine, direction: direction, keep: ["image_originals"] }
      get guide_admin_transfer_path(**route)
      assert_response :success
      assert_select ".move-brief", /¿Quién puede entrar/
      assert_select ".move-choice-group summary", /Archivos, mensajes y borradores/
      assert_select ".move-choice-group", /Fotos originales/
      assert_select ".move-step", /dos copias/
      refute_match(/translation missing|Optional steps|Make two offline copies/i, response.body)
      get guide_admin_transfer_path(**route, format: :txt)
      assert_includes response.body, 'bin/forum-move summary "$DIRECTORY" --es'
      assert_includes response.body, "export PRESERVE_IMAGE_ORIGINALS=yes"
      assert_includes response.body, "[x] Fotos originales"
    end
  end

  test "count-only summaries verify each fixture without listing private rows or table names" do
    %w[phpbb33 smf21 mybb18].each do |engine|
      path = build_package(engine)
      report = BoardMove::Inventory.report(path)
      summary = BoardMove::Summary.inventory(report)
      assert_equal 2, summary[:records]["post"]
      assert_equal 1, summary[:warnings]
      assert_equal 1, summary.dig(:backup, :unmapped)
      assert_equal 1, summary.dig(:backup, :different)
      [false, true].each do |spanish|
        text = BoardMove::Summary.text(report, spanish: spanish)
        assert_includes text, spanish ? "Mensajes 2" : "Posts 2"
        assert_includes text, spanish ? "Falta comparar" : "Access has not been compared"
        refute_match(/Club records|Roy|Private words|secret_tool|source warning/, text)
      end
    end
  end

  test "received records agree with RubyBoard receipts and fresh private exports on all three routes" do
    sign_in @owner
    %w[phpbb33 smf21 mybb18].each do |engine|
      ApplicationRecord.transaction(requires_new: true) do
        directory = build_package(engine)
        trial = BoardMove::Import.new(directory, source: engine)
        trial.run
        assert_empty MoveReceipt.all
        assert_equal({ owner_only_forums: 1, disabled_authors: 1 }, trial.holds)
        job = BoardMove::Import.new(directory, source: engine)
        job.run(apply: trial.approval)
        receipt = MoveReceipt.find_by!(source: engine)
        assert_equal 2, receipt.retained("post")
        assert_equal 1, receipt.exceptions
        assert_equal 1, BoardMove::Summary.backup(receipt.review).fetch(:unmapped)
        assert_equal 0, Forum.visible_to(nil).count
        assert_equal 0, Forum.visible_to(Member.find_by!(name: "Roy")).count
        assert_equal 1, Forum.visible_to(@owner).count
        get admin_import_audit_path(engine)
        assert_response :success
        assert_select "#import-summary", /Forums 1 · Topics 1 · Posts 2/
        assert_select "#import-summary", /Warnings 1/
        assert_select "#import-summary", /Tables with no mapping 1/
        refute_match(/Private words|source warning/, response.body)

        output = @root.join("return-#{engine}").tap { |directory| directory.mkdir(0o700) }
        BoardMove::Export.run(output)
        inventory = BoardMove::Inventory.report(output)
        totals = BoardMove::Summary.inventory(inventory)[:records]
        assert_equal [1, 1, 2], totals.values_at("forum", "topic", "post")
        raise ActiveRecord::Rollback
      end
    end
  end

  test "a changed forum hold blocks the final step of a resumed transfer" do
    directory = build_package("mybb18")
    trial = BoardMove::Import.new(directory, source: "lake")
    trial.run
    staged = BoardMove::StagedImport.new(directory, source: "lake")
    assert_raises(Interrupt) do
      staged.resume!(apply: trial.approval, batch_size: 1) { raise Interrupt }
    end
    Forum.sole.update!(access_mode: "public")
    error = assert_raises(BoardMove::Invalid) do
      BoardMove::StagedImport.new(directory, source: "lake").resume!(apply: trial.approval)
    end
    assert_match(/Imported access changed/, error.message)
    assert_empty MoveReceipt.all
    assert_equal 1, MoveCheckpoint.count
  end

  test "offline command refuses a damaged package before printing a summary" do
    path = build_package("mybb18")
    args = [{ "OFFLINE_COPY" => "yes" }, "bin/forum-move", "summary", path.to_s]
    output, _, result = Open3.capture3(*args, "--es")
    assert result.success?
    assert_includes output, "Foros 1"
    path.join("discussions.jsonl").open("a") { |file| file.puts "{}" }
    output, _, result = Open3.capture3(*args)
    refute result.success?
    assert_empty output
  end

  private

  def build_package(engine)
    path = @root.join(engine).tap { |directory| directory.mkdir(0o700) }
    BoardMove::Package.new(path).write(engine) do |out|
      BoardTransfer.new_file(out.discussions) do |file|
        writer = BoardTransfer::Writer.new(file, engine)
        writer.add("forum", id: 21, name: "Club records")
        writer.add("topic", id: 22, title: "Work in progress", pinned: false, locked: false)
        [23, 24].each do |id|
          writer.add("post", id: id, author: 11, name: "Roy", time: 1_500_000_100, body: "Private words")
        end
        writer.finish
      end
      out.add("section", id: 1, name: "Earlier", position: 1)
      out.add("branch", id: 21, section: 1, parent: 0, position: 1, description: "", access: "staff")
      out.add("member", id: 11, name: "Roy", time: 1_500_000_000, signature: "", status: "active")
      out.add("table", table: engine == "smf21" ? "messages" : "posts", rows: 3)
      out.add("table", table: "secret_tool", rows: 5)
      out.add("issue", kind: "post", id: 25, reason: "source warning")
    end
    path
  end
end
