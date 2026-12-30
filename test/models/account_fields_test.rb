require "test_helper"

class AccountFieldsTest < ActiveSupport::TestCase
  setup do
    @record = { "engine" => "phpbb33", "values" => { "user_jabber" => "personal@example.test",
      "user_options" => 2**30 + 9, "user_new" => 0 }, "context" => { "new_member_post_limit" => 4 } }
  end

  test "an account record has a closed list of scalar fields and a matching engine" do
    assert_equal @record, BoardMove::AccountFields.parse(JSON.generate(@record))
    invalid = [nil, "", [], {}, @record.merge("opaque" => "ignored"),
      @record.merge("engine" => "mybb18"), @record.merge("engine" => "unknown"),
      @record.merge("reading" => { "show_images" => 1 }), @record.merge("reading" => { "other" => true }),
      @record.merge("values" => { "password" => "secret" }), @record.merge("values" => { "user_options" => 2**32 }),
      @record.merge("values" => { "user_options" => 1.0 }), @record.merge("values" => { "user_jabber" => "a\0b" }),
      @record.merge("values" => { "user_birthday" => "1" * 4097 }), @record.merge("context" => { "warning_enable" => 1 })]
    invalid.each do |fields|
      error = assert_raises(BoardMove::Invalid) { BoardMove::MemberEvidence.validate!("account_fields" => fields) }
      assert_not_includes error.message, "personal"
    end
    assert_raises(BoardMove::Invalid) { BoardMove::MemberEvidence.validate!("status" => "guest", "account_fields" => @record) }
    assert_raises(BoardMove::Invalid) { BoardMove::AccountFields.parse("personal@example.test") }
  end

  test "the protected account baseline must be present, verifiable and tied to the destination" do
    original = JSON.generate(@record)
    data = { "baseline" => "7" * 64, "account_fields" => original, "fields_written" => "{}" }
    entry = { "kind" => "member_evidence", "table" => "member_evidence", "member" => 4, "id" => 4,
      "time" => 0, "data" => data }
    valid = BoardMove::HistoryRecord.build(entry, engine: "smf21", origin: "1" * 32)
    assert_equal data, valid["data"]
    [data.except("account_fields"), data.except("fields_written"), data.merge("fields_written" => original),
      data.merge("fields_written" => "bad"), data.merge("account_fields" => "{}")].each do |change|
      assert_raises(BoardMove::Invalid) { BoardMove::HistoryRecord.validate!(valid.merge("data" => change)) }
    end
  end

  test "later changes to native media settings follow the reader across profiles" do
    issues = []
    adapter = BoardMove::NativeAccountFields.new(nil, "mybb18", issue: ->(*row) { issues << row })
    written = { "engine" => "mybb18", "values" => { "showimages" => 1, "showavatars" => 0,
      "showsigs" => 1, "showvideos" => 1, "birthday" => "" }, "context" => {} }
    evidence = { "account_fields" => JSON.generate(@record), "fields_written" => JSON.generate(written) }
    assert_equal @record, adapter.recover(1, evidence, written)
    changed = written.deep_dup
    changed["values"].merge!("showimages" => 0, "showvideos" => 0)
    assert_equal @record.merge("reading" => { "show_images" => false, "show_videos" => false }),
      adapter.recover(1, evidence, changed)
    assert_empty issues
    changed["values"]["birthday"] = "1-12-"
    assert_equal changed, adapter.recover(1, evidence, changed)
    assert_nil adapter.recover(1, evidence, nil)
    assert_equal 2, issues.size
    assert_not_includes issues.to_json, "personal"
    assert_not_includes issues.to_json, "1-12-"
  end

  test "a later same-profile deletion cannot revive an earlier private field" do
    adapter = BoardMove::NativeAccountFields.new(nil, "phpbb33", issue: ->(*) { flunk })
    written = @record.deep_dup
    written["values"]["user_jabber"] = "later@example.test"
    evidence = { "account_fields" => JSON.generate(@record), "fields_written" => JSON.generate(written) }
    current = written.deep_dup
    current["values"]["user_jabber"] = ""
    assert_equal current, adapter.recover(1, evidence, current)
    current["values"].delete("user_jabber")
    assert_equal current, adapter.recover(1, evidence, current)
  end

  test "claims recheck encrypted standing independently of a stale queue flag" do
    owner = create_member(name: "Host", role: "owner")
    member = Member.create!(name: "Archive", suspended_at: Time.current)
    identity = ArchiveIdentity.create!(member: member, status: "active", account_fields: @record)
    ImportReference.create!(kind: "author", source: "club", original_id: 24, local_id: member.id, original_name: member.name)
    refute_includes identity.stored_account_fields_before_type_cast, "personal"
    assert_equal @record, identity.reload.account_fields
    code = identity.issue!(owner, "correct horse battery staple")
    @record["values"]["user_new"] = 1
    identity.update!(account_fields: @record)
    assert_equal identity, ArchiveIdentity.standing_review.sole
    identity.update_column(:standing_review_required, false)
    assert_includes identity.reload.claim_holds, :source_standing
    assert_raises(ArchiveIdentity::Unavailable) { identity.issue!(owner, "correct horse battery staple") }
    assert_raises(ArchiveIdentity::Unavailable) { ArchiveIdentity.claim!(code, "new private password", "new private password") }
    refute member.reload.login_allowed?
    assert_equal 0, Sanction.count
  end
end
