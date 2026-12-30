require "test_helper"

class ReportReasonTest < ActiveSupport::TestCase
  test "disabled by default, order is stable, and the selector changes on edit" do
    first = ReportReason.create!(label: " First ")
    assert_equal "First", first.label
    assert_not first.enabled?
    assert_not first.require_details?
    assert_equal 0, first.position
    assert_equal "reason:#{first.id}:0", first.selector
    last = ReportReason.create!(label: "Last", position: 65_535, enabled: true)
    second = ReportReason.create!(label: "Second", enabled: true)
    assert_equal [first, second, last], ReportReason.ordered.to_a
    assert_equal [second, last], ReportReason.available.to_a
    old = ReportReason.find(first.id)
    first.update!(enabled: true)
    assert_equal "reason:#{first.id}:1", first.selector
    assert_raises(ActiveRecord::StaleObjectError) { old.update!(position: 4) }
  end

  test "plain labels are unique including accents, Unicode case and canonical equivalents" do
    ["", nil, "   ", "<b>", "one\ntwo", "one\u0000", "\u202Ehide", "\u2028", "a" * 101].each do |label|
      assert_not ReportReason.new(label: label).valid?
    end
    reason = ReportReason.create!(label: "Árbol")
    duplicate = ReportReason.new(label: " a\u0301RBOL ")
    assert_not duplicate.valid?
    assert duplicate.errors.of_kind?(:label, :taken)
    reason.update!(label: "ÁRBOL")
    assert ReportReason.create!(label: "ü" * 100)
    [-1, 65_536, "1.5", "1a", nil].each do |value|
      assert_not ReportReason.new(label: "Other", position: value).valid?
    end
  end

  test "only an existing post-capable source can be adopted, once and without reassignment" do
    eligible = imported(0, "post,profile")
    ineligible = imported(1, "profile")
    unknown = imported(2, "post,plugin")
    [ineligible.id, unknown.id, unknown.id + 1, "#{eligible.id}junk"].each do |id|
      assert_not ReportReason.new(label: "Unrelated", imported_reason_record_id: id).valid?
    end
    active = ReportReason.create!(label: "Wrong forum", imported_reason_record: eligible)
    assert_equal eligible.id, active.reload.imported_reason_record_id
    assert_not ReportReason.new(label: "Duplicate", imported_reason_record: eligible).valid?
    assert_raises(ActiveRecord::ReadonlyAttributeError) { active.update!(imported_reason_record_id: nil) }
    assert_equal eligible.id, active.reload.imported_reason_record_id
    active.update!(label: "Off topic", enabled: true)
    assert_equal "Wrong forum", eligible.reload.original_label
  end

  test "report snapshots are read-only and the minimum is checked at the model boundary" do
    author = create_member(name: "Author")
    reporter = create_member(name: "Reporter")
    forum = Category.create!(name: "Club").forums.create!(name: "Public", access_mode: "public")
    post = forum.start_topic(author, "Thread", "Text").posts.sole
    reason = ReportReason.create!(label: "Custom", require_details: true, enabled: true)
    assert_raises ActiveRecord::RecordInvalid do
      Report.submit!(reporter, post.id, category: reason.selector, details: " x ", revision: 0)
    end
    report = Report.submit!(reporter, post.id, category: reason.selector, details: "xyz", revision: 0)
    assert_raises(ActiveRecord::ReadonlyAttributeError) { report.update!(reason_label: "Changed") }
    assert_raises(ActiveRecord::ReadonlyAttributeError) { report.update!(reason_requires_details: false) }
    assert_equal ["Custom", true], report.reload.values_at(:reason_label, :reason_requires_details)
  end

  private

  def imported(id, scope)
    ImportedReasonRecord.create!(source: "test", catalog: "1" * 32, engine: "mybb18", kind: "reason", origin_id: id,
      fields: { "title" => "Wrong forum", "appliesto" => scope, "disporder" => 10, "extra" => 0 })
  end
end
