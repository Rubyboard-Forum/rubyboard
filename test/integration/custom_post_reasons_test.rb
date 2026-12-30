require "test_helper"

class CustomPostReasonsTest < ActionDispatch::IntegrationTest
  setup do
    @author = create_member(name: "Winter")
    @reporter = create_member(name: "Finch")
    @reviewer = create_member(name: "Sparrow", role: "owner")
    @forum = Category.create!(name: "Club").forums.create!(name: "Field notes", access_mode: "public")
    @post = @forum.start_topic(@author, "Nesting", "Please check this").posts.sole
    @reason = ReportReason.create!(label: 'Spoilers & "leaks"', require_details: true, enabled: true)
  end

  test "custom reasons are separate from translated built-ins and hidden options never appear" do
    @reason.update!(position: 5)
    earlier = ReportReason.create!(label: "Spam", position: 4, enabled: true)
    later = ReportReason.create!(label: "Other", position: 5, enabled: true)
    hidden = ReportReason.create!(label: "Under discussion")
    sign_in @reporter
    get new_post_report_path(@post)
    assert_response :ok
    assert_select "select[name=category][required] optgroup", count: 2
    assert_equal Report::CATEGORIES.keys, option_values("Standard reasons")
    assert_equal [earlier.selector, @reason.selector, later.selector], option_values("Board reasons")
    assert_select "option[value=?]", @reason.selector, text: "* #{@reason.label}"
    assert_select "option[value=?]", later.selector, text: later.label
    assert_select "select[aria-describedby=reason-details-hint], textarea[aria-describedby=reason-details-hint]", count: 2
    assert_select "#reason-details-hint", text: /at least 3 characters/
    assert_includes response.body, "Spoilers &amp; &quot;leaks&quot;"
    refute_includes response.body, hidden.label
    assert_no_difference "Report.count" do
      submit(hidden.selector, "Private explanation")
      assert_response :unprocessable_content
      submit("other", "")
      assert_response :unprocessable_content
    end
    submit(later.selector, "", reason_label: "Not trusted", reason_requires_details: true)
    assert_response :see_other
    report = Report.sole
    assert_equal "Other", report.reason_label
    assert_equal false, report.reason_requires_details
    assert_empty report.details
  end

  test "the submitter and moderator see the selected snapshot, the warned author never does" do
    sign_in @reporter
    selected = @reason.selector
    original = @reason.label
    assert_no_difference %w[Report.count ReportEvidence.count] do
      ["", "  x  ", "   éx\u00a0", "x" * 2001].each do |text|
        submit(selected, text, reason_requires_details: false)
        assert_response :unprocessable_content
        assert_select "option[value=?][selected]", selected
      end
    end
    assert_difference %w[Report.count ReportEvidence.count], 1 do
      submit(selected, "  A&B  ", reason_label: "Changed", reason_requires_details: false)
      assert_redirected_to reports_path
    end
    @reason.update!(label: "Revised label", require_details: false, enabled: false)
    @reason.destroy!
    report = Report.sole
    assert_equal ["other", original, true, "A&B"], report.values_at(:category, :reason_label, :reason_requires_details, :details)
    assert_equal @post.body, report.evidence.body
    refute_includes report.details_before_type_cast, "A&B"
    get reports_path
    assert_includes response.body, "Spoilers &amp; &quot;leaks&quot;"
    refute_includes response.body, "A&amp;B"
    receipt = entries(@reporter, "report_receipt").sole
    assert_equal [original, true, "A&B"], receipt.values_at("reason_label", "reason_requires_details", "details")
    assert_empty entries(@reviewer, "report_receipt")

    delete session_path
    sign_in @reviewer
    get moderation_reports_path
    assert_includes response.body, "Spoilers &amp; &quot;leaks&quot;"
    get moderation_report_path(report)
    assert_includes response.body, "Spoilers &amp; &quot;leaks&quot;"
    assert_includes response.body, "A&amp;B"
    report.claim!(@reviewer)
    report.resolve!(@reviewer, disposition: "warning", reason: "Please add spoiler tags.")
    delete session_path
    sign_in @author
    get reports_path
    assert_includes response.body, "Please add spoiler tags."
    refute_includes response.body, "Spoilers &amp;"
    assert_empty entries(@author, "report_receipt")
    warning = entries(@author, "warning").sole
    assert_equal "Please add spoiler tags.", warning["reason"]
    assert_empty warning.keys & %w[reason_label reason_requires_details details]
  end

  test "stale or malformed selectors never turn into another choice, and keep typed details" do
    sign_in @reporter
    selected = @reason.selector
    @reason.update!(require_details: false)
    assert_no_difference %w[Report.count ReportEvidence.count] do
      [selected, "reason:0:1", "reason:#{@reason.id}:01", "reason:9999999999999999999:0", "#{@reason.selector}x"].each do |invalid|
        submit(invalid, "Typed explanation")
        assert_response :unprocessable_content
        assert_includes response.body, "Choose a reason again"
        assert_select "textarea[name=report_details]", text: "Typed explanation"
        assert_select "select[name=category] > option[value='']", count: 1
        assert_select "select[name=category] option[selected]:not([value=''])", count: 0
      end
      current = @reason.selector
      @reason.update!(enabled: false)
      submit(current)
      assert_response :unprocessable_content
      submit(@reason.selector)
      assert_response :unprocessable_content
      assert_select "optgroup", count: 0
      assert_select "#reason-details-hint, select[aria-describedby], textarea[aria-describedby]", count: 0
      @reason.destroy!
      submit(current)
      assert_response :unprocessable_content
    end
    submit("other", "x", reason_label: "Fake")
    report = Report.sole
    assert_nil report.reason_label
    assert_not report.reason_requires_details
    assert_equal "Other", report.reason_name
  end

  test "Spanish member sees localized requirements and stale form feedback" do
    @reporter.update!(locale: "es-ES")
    sign_in @reporter
    get new_post_report_path(@post)
    assert_equal [@reason.selector], option_values("Motivos del foro")
    assert_select "option[value=?]", @reason.selector, text: "* #{@reason.label}"
    assert_select "#reason-details-hint", text: /al menos 3 caracteres/
    selected = @reason.selector
    submit(selected, "xx")
    assert_response :unprocessable_content
    assert_includes response.body, "debe contener al menos 3 caracteres"
    @reason.update!(label: "Otro motivo")
    submit(selected)
    assert_response :unprocessable_content
    assert_includes response.body, "Vuelve a elegir un motivo"
  end

  test "a valid custom reason never grants access or bypasses a revision check" do
    sign_in @author
    assert_no_difference "Report.count" do
      submit(@reason.selector)
      assert_response :forbidden
      delete session_path
      sign_in @reporter
      submit(@reason.selector, "Concern", post_revision: 100)
      assert_response :see_other
      @forum.update!(access_mode: "staff")
      submit(@reason.selector)
      assert_response :not_found
    end
  end

  test "private messages and direct post warnings still require their own built-in categories" do
    message = PrivateMessage.deliver!(@author, @reporter.id, body: "Plain note", key: SecureRandom.hex(16))
    sign_in @reporter
    get new_message_report_path(message_id: message.id)
    assert_select "option[value=?]", @reason.selector, count: 0
    assert_no_difference "MessageReport.count" do
      post message_reports_path, params: { message_id: message.id, category: @reason.selector }
      assert_response :unprocessable_content
    end
    delete session_path
    sign_in @reviewer
    get new_post_warning_path(@post)
    assert_select "option[value=?]", @reason.selector, count: 0
    revision = css_select("input[name=revision]").first["value"]
    assert_no_difference "Report.count" do
      post post_warning_path(@post), params: { category: @reason.selector, revision: revision, reason: "No such option" }
      assert_response :unprocessable_content
    end
  end

  private

  def submit(category, details = "Observation", **extras)
    post post_reports_path(@post), params: { category: category, post_revision: 0, report_details: details }.merge(extras)
  end

  def option_values(group)
    css_select("optgroup[label='#{group}'] option").map { |option| option["value"] }
  end

  def entries(member, type)
    file = PersonalArchive.new(member).build
    Zip::File.open_buffer(StringIO.new(file.read)) do |zip|
      return zip.read("data.jsonl").lines.map { |line| JSON.parse(line) }.select { |row| row["type"] == type }
    end
  ensure
    file&.close
  end
end
