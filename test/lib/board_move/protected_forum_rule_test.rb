require "minitest/autorun"
require_relative "../../../lib/board_transfer"
require_relative "../../../lib/board_move"
require_relative "../../../lib/board_move/history_cipher"
require_relative "../../../lib/board_move/history_record"

class ProtectedForumRuleTest < Minitest::Test
  Record = BoardMove::ForumRuleRecord
  Archive = BoardMove::ProtectedForumRule
  History = BoardMove::HistoryRecord
  Invalid = BoardMove::Invalid

  def setup
    @base = { engine: "smf21", signature: "a" * 64, origin: "c" * 32, index: 1 }
    @original = { "forum_rules" => "<t>Private text</t>", "forum_rules_link" => "https://example.test/hidden",
      "forum_rules_uid" => "abcdefgh", "forum_rules_bitfield" => "AQ==", "forum_rules_options" => 7 }
    @published = { "mode" => "link", "title" => "Lending", "body" => "", "link" => "https://example.test/club?a=1&b=9" }
    @draft = { "mode" => "compose", "title" => "Members", "body" => "Pending wording", "link" => "" }
    @row = { "type" => "forum_rule", "engine" => "phpbb33", "origin_id" => 77, "label" => "Before",
      "scope" => "discussion", "forum" => 2, "original" => @original, "presentation" => @published, "prepared" => @draft }
  end

  def test_three_distinct_bodies_at_the_native_storage_limit
    original = @original.merge("forum_rules" => "\u0001" * 65_535)
    row = @row.merge("original" => original, "presentation" => @draft.merge("body" => '"' * 65_535),
      "prepared" => @draft.merge("body" => "\t" * 65_534 + "x"))
    before = JSON.generate(row)
    record = Archive.build(row, **@base)
    assert_equal before, JSON.generate(row)
    cipher = BoardMove::HistoryCipher.new(SecureRandom.random_bytes(32))
    key = ["test", "smf21", 1]
    sealed = cipher.seal(record, key)
    refute_includes sealed, "Members"
    read = History.validate!(cipher.open(sealed, key))
    assert_equal row, Archive.read(read)
    assert_equal({ "forum" => 2 }, read["original"])
    assert_includes History::NATIVE_ONLY, record["kind"]
    assert_raises(Invalid) { Archive.build(row.merge("original" => original.merge("forum_rules" => "ą" * 32_768)), **@base) }
  end

  def test_non_discussion_scope_has_no_live_location_or_presentation
    %w[category redirect unknown].each do |scope|
      entry = @row.except("prepared").merge("scope" => scope, "forum" => 0, "presentation" => nil)
      record = Archive.build(entry, **@base)
      assert_equal({}, record["original"])
      assert_equal entry, Archive.read(record)
      [{ "prepared" => @draft }, { "presentation" => @published }, { "forum" => 12 }].each do |changes|
        assert_raises(Invalid) { Archive.build(entry.merge(changes), **@base) }
      end
    end
  end

  def test_incomplete_or_conflicting_evidence_fails_validation
    record = Archive.build(@row, **@base)
    payload = record.fetch("data")
    changes = [{ "forum" => 3 }, { "original" => {} }, { "member" => 2 }, { "table" => "ranks" },
      { "data" => payload.merge("record" => "{") }, { "data" => payload.merge("signature" => "old") },
      { "data" => payload.merge("record" => payload["record"].sub("forum_rules\"", "other_field\"")) },
      { "data" => payload.merge("notes" => "unrelated") }, { "engine" => "rubyboard" }]
    changes.each { |change| assert_raises(Invalid) { History.validate!(record.merge(change)) } }
    bad = [@row.except("presentation"), @row.merge("prepared" => nil), @row.merge("engine" => "mybb18"),
      @row.merge("original" => @original.merge("other" => "field")), @row.merge("origin_id" => -1),
      @row.merge("forum" => 0), @row.merge("source_password" => "extra"), @row.merge("scope" => "staff")]
    bad.each { |row| assert_raises(Invalid) { Record.validate!(row) } }
  end

  def test_link_and_body_are_mutually_exclusive
    assert Record.valid_presentation?(@published)
    assert Record.valid_presentation?(@draft)
    refute Record.valid_presentation?(@published.merge("body" => "Hidden"))
    refute Record.valid_presentation?(@draft.merge("link" => @published.fetch("link")))
    refute Record.valid_presentation?(@draft.merge("body" => "\n\t "))
    refute Record.valid_presentation?(@draft.merge("title" => "x" * 201))
    refute Record.valid_presentation?(@draft.merge("title" => "New\nTitle"))
    refute Record.valid_presentation?(@draft.merge("mode" => "other"))
    ["#fragment", "/account", "//example.test", "file:///local", "https:", "mailto:user@example.test",
      "http://example.test:99999/", "https://user:pass@example.test", "https://example.test\\path",
      "https://example.test/\n", "https://example.test/#{"x" * 2048}"].each do |link|
      refute Record.valid_presentation?(@published.merge("link" => link))
    end
  end
end
