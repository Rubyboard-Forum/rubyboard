require "minitest/autorun"
require "pathname"
require_relative "../../../lib/board_transfer"
require_relative "../../../lib/board_move"
require_relative "../../../lib/board_move/native_media"
require_relative "../../../lib/board_move/native_hidden_files"

class NativeHiddenSourceFileTest < Minitest::Test
  Bytes = "Native synthetic file\x00\xff".b.freeze
  Result = Struct.new(:rows)
  class FixtureDatabase
    attr_accessor :invalid
    attr_reader :queries
    def initialize(engine)
      @engine, @queries = engine, []
    end
    def table_names = %w[attachments]
    def query(sql)
      @queries << sql
      phpbb = @engine.start_with?("phpbb")
      smf = @engine.start_with?("smf")
      if sql.include?("SHOW COLUMNS")
        rows = phpbb ? [%w[download_count int],%w[filetime int],%w[attach_comment text]] : smf ? [%w[downloads int]] : [%w[downloads int],%w[dateuploaded int]]
        rows.each { |column| column[1] = "int unsigned" if column[1] == "int" }
        return Result.new(rows)
      end
      raise "Unexpected fixture query" unless sql.include?("FROM {prefix}attachments a")
      return Result.new([]) if sql.include?(">51")
      state = smf || @engine == "phpbb30" ? 0 : phpbb ? 2 : -1
      values = [51,42,"fixture", "Earlier &amp; résumé.pdf",Bytes.bytesize,smf ? 1 : 0,phpbb ? 0 : 1,phpbb ? 71 : 0,
        42,71,13,12,100,state,1,1]
      values << 0 if smf
      values << 9
      values << (@invalid ? -1 : 123) if sql.include?("a.filetime") || sql.include?("a.dateuploaded")
      values << (@invalid ? "bad\0comment" : "Private &amp; caption") if sql.include?("a.attach_comment")
      Result.new([values])
    end
  end
  class FixtureMedia
    def path = Pathname.new("/synthetic/fixture")
    def hidden_attachment_path(*) = path
    def hidden_file_signature(*) = [1,2,1,Bytes.bytesize]
    def each_hidden_file_reference = yield(path)
    def guard_hidden_files(*) = nil
    def hidden_file_bytes(*) = Bytes
  end

  def setup
    @previous = ENV.to_h.slice("PRESERVE_HIDDEN_FILES","PRESERVE_POST_FILES","HISTORY_KEY_FILE")
    ENV["HISTORY_KEY_FILE"]="synthetic-test-only"
  end
  def teardown
    %w[PRESERVE_HIDDEN_FILES PRESERVE_POST_FILES HISTORY_KEY_FILE].each { |key| ENV[key]=@previous[key] }
  end

  def rows(engine,preserve:, invalid:false)
    ENV["PRESERVE_HIDDEN_FILES"]="yes"
    ENV["PRESERVE_POST_FILES"]=preserve ? "yes" : "no"
    db=FixtureDatabase.new(engine); db.invalid=invalid
    fields = engine.start_with?("smf") ? %w[id_msg id_topic id_board id_member poster_time] : engine.start_with?("phpbb") ? %w[post_id topic_id forum_id poster_id post_time] : %w[pid tid fid uid dateline]
    kind = %w[smf20 smf21 phpbb30].include?(engine) ? "pending" : "removed"
    table=engine.start_with?("smf") ? "messages" : "posts"
    parent=BoardMove::HistoryRecord.build({ "kind"=>kind,"table"=>table,"id"=>42,"time"=>100,"post"=>42,"member"=>12,
      "data"=>fields.zip([42,71,13,12,100]).to_h },engine:engine,origin:"a"*32)
    parents={42=>BoardMove::HiddenFile.parent_reference(parent)}
    issues=[]
    adapter=BoardMove::NativeHiddenFiles.new(db,engine,issue:->(*args) { issues<<args })
    media=FixtureMedia.new
    adapter.prepare(media,parents)
    output=[]
    adapter.each_file(media,parents) { |*file| output<<file }
    [output,issues,db.queries]
  end

  def test_stock_family_metadata_and_download_count_are_separate_and_opt_in
    BoardMove::ENGINES.each do |engine|
      files,issues,queries = rows(engine,preserve:true)
      assert_empty issues
      assert_equal 1,files.size
      parent,id,name,bytes,downloads,source=files.first
      assert_equal [51,Bytes,9],[id,bytes,downloads]
      assert_equal 42,parent.fetch("id")
      if engine.start_with?("phpbb")
        assert_equal({"filename"=>"Earlier & résumé.pdf","uploaded"=>123,"comment"=>"Private & caption"},source)
      elsif engine.start_with?("smf")
        assert_equal({"filename"=>"Earlier & résumé.pdf"},source)
      else
        assert_equal({"filename"=>"Earlier &amp; résumé.pdf","uploaded"=>123},source)
      end
      off,issues,queries=rows(engine,preserve:false)
      assert_empty issues
      assert_equal [id,name,bytes,downloads,nil],off.first.drop(1)
      refute queries.any? { |sql| sql.include?("a.filetime") || sql.include?("a.attach_comment") || sql.include?("a.dateuploaded") }
    end
  end

  def test_malformed_optional_metadata_does_not_discard_verified_file_or_leak_details
    files,issues,=rows("phpbb33",preserve:true,invalid:true)
    assert_equal 1,files.size
    assert_equal({"filename"=>"Earlier & résumé.pdf"},files.first.last)
    assert_equal 2,issues.size
    refute_includes issues.inspect,"bad"
  end
end
