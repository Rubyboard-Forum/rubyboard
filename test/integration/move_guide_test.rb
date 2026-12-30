require "test_helper"

class MoveGuideTest < ActionDispatch::IntegrationTest
  test "the checklist separates native source records from access snapshots on write" do
    sign_in(create_member(name: "Host", role: "owner"))
    BoardMove::ENGINES.each do |engine|
      get guide_admin_transfer_path(engine: engine, direction: "in", keep: %w[community], format: :txt)
      assert_response :ok
      assert_includes response.body, "export PRESERVE_COMMUNITY=yes"
      assert_includes response.body, "docs/imports/community-history.md"
      assert_not_includes response.body, "PRESERVE_ACCESS"
      get guide_admin_transfer_path(engine: engine, direction: "out", keep: %w[access], format: :txt)
      assert_response :ok
      assert_includes response.body, "export PRESERVE_ACCESS=yes"
      assert_includes response.body, "bin/forum-move compare-access"
      assert_includes response.body, "docs/imports/access-snapshots.md"
      assert_not_includes response.body, "PRESERVE_COMMUNITY"
    end
  end

  test "only an owner may view or download the offline checklist" do
    get guide_admin_transfer_path
    assert_redirected_to new_session_path
    sign_in(create_member(name: "Reader"))
    get guide_admin_transfer_path
    assert_response :forbidden
    get guide_admin_transfer_path(engine: "smf21", direction: "in", format: :txt)
    assert_response :forbidden
  end

  test "both directions for every supported profile yield a consistent offline checklist" do
    sign_in(create_member(name: "Host", role: "owner"))
    get admin_transfer_path
    assert_select "a[href=?]", guide_admin_transfer_path
    get guide_admin_transfer_path
    assert_response :success
    assert_select "select[name=engine] option", count: 7
    assert_select "pre", count: 0
    assert_equal BoardMove::ENGINES.sort, BoardMove::Guide::PROFILES.keys.sort
    assert_no_difference %w[Member.count Forum.count MoveReceipt.count] do
      BoardMove::ENGINES.product(%w[in out]).each do |engine, direction|
        url = { engine: engine, direction: direction }
        get guide_admin_transfer_path(**url)
        assert_response :success
        assert_select ".move-guide h3", count: 6
        assert_select "a[href=?]", guide_admin_transfer_path(**url, format: :txt)
        shown = css_select(".move-guide code").map(&:text)
        get guide_admin_transfer_path(**url, format: :txt)
        assert_response :success
        assert_equal "text/plain", response.media_type
        assert_match(/attachment/, response.headers["Content-Disposition"])
        text = response.body.gsub(/^    /, "")
        shown.each { |commands| assert_includes text, commands }
        assert_includes text, "export HISTORY_KEY_FILE="
        assert_includes text, "PRESERVE_IMAGE_ORIGINALS=yes"
        assert_includes text, "PRESERVE_POST_FILES=yes"
        assert_includes text, "Upload dates may be visible on phpBB and MyBB."
        assert_includes text, "PRESERVE_HIDDEN_FILES=yes"
        assert_includes text, 'bin/forum-move compare-content "$DIRECTORY" /srv/private/return-001'
        assert_includes text, "PRESERVE_DRAFTS=yes"
        refute_includes text, "export PRESERVE_DRAFTS=yes"
        assert_includes text, "docs/imports/forum-drafts.md"
        if engine == "smf20"
          assert_includes text, "SMF 2.0 has no draft editor"
          assert_includes text, "SMF 2.0 displays photos below the post"
          assert_includes text, "Keep the history table"
        else
          if engine.start_with?("phpbb")
            assert_includes text, "recover addresses"
          else
            assert_includes text, "Preserve private message draft deadlines on return."
          end
          assert_includes text, "photo between paragraphs"
        end
        if direction == "in"
          assert_includes text, "bin/board init --empty"
          assert_includes text, "Complete /setup"
          assert_includes text, "bin/forum-move read #{engine}"
          assert_includes text, "APPLY=reviewed_digest bin/board task board:move_in"
          assert_includes text, "bin/board task board:verify_access"
          refute_includes text, "prepare-history"
        else
          refute_includes text, "bin/board init --empty"
          refute_includes text, "bin/board task board:verify_access"
          assert_includes text, "bin/board task board:move_out"
          assert_includes text, "APPLY=reviewed_digest bin/forum-move write #{engine}"
          assert_includes text, "prepare-history #{engine}"
        end
      end
    end
  end

  test "each route exports exactly the selected options and saves the same steps" do
    sign_in(create_member(name: "Host", role: "owner"))
    BoardMove::ENGINES.product(%w[in out]).each do |engine, direction|
      route = { engine: engine, direction: direction }
      choices = %w[image_originals post_files hidden_files group_mail undeliverable_mail mail_files drafts]
      if direction == "in"
        choices << "visibility"
        choices << "message_reports" if engine.start_with?("phpbb")
        choices << "smf_cases" if engine.start_with?("smf")
        choices << "mail_receipts" if engine == "mybb18"
        choices.concat(%w[notepads staff_notes]) if engine == "mybb18"
        choices.concat(%w[community configuration watches])
        choices << "alerts" if %w[phpbb31 phpbb32 phpbb33 smf21].include?(engine)
        choices.concat(%w[hidden_polls board_reads subscriptions crawlers]) if engine.start_with?("smf")
        choices << "staff_history" if engine == "mybb18"
        choices.concat(%w[retained_mail inbox_records artwork])
        choices << "smiley_catalog" if engine.start_with?("smf")
        choices << "ranks"
        choices << "notices" if %w[phpbb31 phpbb32 phpbb33].include?(engine)
        choices.concat(%w[reasons forum_rules]) unless engine.start_with?("smf")
        choices << "help" if engine == "mybb18"
        choices.concat(%w[calendar activity]) unless engine.start_with?("phpbb")
      else
        choices.concat(%w[message_reports access])
        choices << "restore_watches" unless engine == "phpbb30"
        choices << "restore_mail_smileys" unless engine.start_with?("smf")
        choices.concat(%w[restore_mail_receipts restore_notepads restore_staff_notes]) if engine == "mybb18"
        choices << "restore_topic_ratings" if engine == "mybb18"
        choices << "restore_board_reads" if engine.start_with?("smf")
      end
      get guide_admin_transfer_path(**route)
      assert_response :success
      assert_equal choices, css_select("#move-options input").map { |input| input["value"] }
      assert_select "#move-options input[checked]", count: 0
      commands = css_select(".move-guide code").map(&:text).join("\n")
      refute_match(/export (PRESERVE|RESTORE)_|MESSAGE_HISTORY=retained/, commands)
      get guide_admin_transfer_path(**route, keep: choices.reverse)
      assert_response :success
      assert_equal choices, css_select("#move-options input[checked]").map { |input| input["value"] }
      assert_select "a[download][href=?]", guide_admin_transfer_path(**route, keep: choices, format: :txt)
      steps = css_select(".move-guide code").map(&:text)
      assert_equal (choices - %w[retained_mail restore_watches restore_board_reads restore_mail_smileys restore_mail_receipts restore_notepads restore_staff_notes restore_topic_ratings]).map(&:upcase), steps.join("\n").scan(/^export PRESERVE_(\w+)=yes$/).flatten
      expected_restore = direction == "out" && engine != "phpbb30" ? ["WATCHES"] : []
      expected_restore << "MAIL_SMILEYS" if direction == "out" && !engine.start_with?("smf")
      expected_restore.concat(%w[MAIL_RECEIPTS NOTEPADS STAFF_NOTES]) if direction == "out" && engine == "mybb18"
      expected_restore << "TOPIC_RATINGS" if direction == "out" && engine == "mybb18"
      expected_restore << "BOARD_READS" if direction == "out" && engine.start_with?("smf")
      assert_equal expected_restore, steps.join("\n").scan(/^export RESTORE_(\w+)=yes$/).flatten
      assert_equal (choices & %w[message_reports smf_cases]).any?, steps.join("\n").include?("bin/forum-move review-cases")
      assert_equal direction == "in", steps.join("\n").include?("MESSAGE_HISTORY=retained")
      get guide_admin_transfer_path(**route, keep: choices, format: :txt)
      assert_response :success
      saved = response.body.gsub(/^    /, "")
      steps.each { |commands| assert_includes saved, commands }
      assert_equal choices.size, saved.scan(/^\[x\] /).size
      get guide_admin_transfer_path(**route, keep: choices - ["drafts"])
      assert_response :success
      assert_equal choices - ["drafts"], css_select("#move-options input[checked]").map { |input| input["value"] }
      refute_includes css_select(".move-guide code").map(&:text).join("\n"), "export PRESERVE_DRAFTS=yes"
    end
  end

  test "only the requested settings enter the commands" do
    sign_in(create_member(name: "Host", role: "owner"))
    get guide_admin_transfer_path(engine: "smf21", direction: "in", keep: %w[activity])
    assert_response :success
    assert_select "#move-options input[checked]", count: 1
    commands = css_select(".move-guide code").map(&:text).join("\n")
    assert_equal ["ACTIVITY"], commands.scan(/^export PRESERVE_(\w+)=yes$/).flatten
    assert_includes commands, "MESSAGE_HISTORY=recent"
    assert_includes response.body, "docs/imports/activity-history.md"
  end

  test "wrong route, repeated and malformed options cannot generate a checklist" do
    sign_in(create_member(name: "Host", role: "owner"))
    [%w[help], %w[forum_rules], %w[drafts drafts], %w[activity activity], ["activity\nunexpected"],
      "activity", { "activity" => "yes" }, [%w[activity]]].each do |keep|
      get guide_admin_transfer_path(engine: "smf21", direction: "in", keep: keep, format: :txt)
      assert_response :not_found
      assert_empty response.body
    end
    get guide_admin_transfer_path(engine: "mybb18", direction: "out", keep: %w[activity])
    assert_response :not_found
    get guide_admin_transfer_path(keep: %w[image_originals])
    assert_response :not_found
  end

  test "unsupported instructions never enter command text" do
    sign_in(create_member(name: "Host", role: "owner"))
    get guide_admin_transfer_path(engine: "smf21; echo example", direction: "in", format: :txt)
    assert_response :not_found
    refute_includes response.body, "echo example"
    get guide_admin_transfer_path(engine: "smf21", direction: ["out"])
    assert_response :not_found
    get guide_admin_transfer_path(format: :txt)
    assert_response :not_found
  end
end
