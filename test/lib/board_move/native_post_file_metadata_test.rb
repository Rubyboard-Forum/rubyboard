require "minitest/autorun"
require_relative "../../../lib/board_transfer"
require_relative "../../../lib/board_move"
require_relative "../../../lib/board_move/history_cipher"
require_relative "../../../lib/board_move/history_record"
require_relative "../../../lib/board_move/native_post_file_archive"

class NativePostFileMetadataTest < Minitest::Test
  class Identity
    attr_accessor :valid
    attr_reader :primed

    def initialize
      @valid = true
    end

    def prime(posts) = @primed = posts.to_a
    def capture(post)
      "b" * 64 if @valid && post == 91
    end
    def matches?(post, digest) = capture(post) == digest
  end

  class SealedHistory
    def initialize(cipher)
      @cipher, @records = cipher, []
    end

    def save_post_file(file, bytes:, post:, binding:)
      BoardMove::ProtectedPostFile.each_record(file,bytes:bytes,post:post,binding:binding,engine:"mybb18",origin:"a"*32) do |row|
        @records << @cipher.seal(row,["held-test",@records.size])
      end
    end

    def post_files
      @records.each_with_index.lazy.map { |token,index| @cipher.open(token,["held-test",index]) }
    end
  end

  class Package
    attr_reader :files
    def initialize = @files = []
    def image(kind,bytes,**fields) = @files << [kind,bytes,fields]
  end

  def setup
    @previous = ENV["PRESERVE_POST_FILES"]
    ENV["PRESERVE_POST_FILES"] = "yes"
    @identity = Identity.new
    @warnings = []
    @history = SealedHistory.new(BoardMove::HistoryCipher.new(SecureRandom.random_bytes(32)))
  end

  def teardown
    ENV["PRESERVE_POST_FILES"] = @previous
  end

  def archive
    reader = BoardMove::NativePostFileArchive.new(nil,"mybb18",issue:->(*args) { @warnings << args })
    reader.instance_variable_set(:@identity,@identity) if reader.enabled?
    reader
  end

  def test_private_held_source_metadata_returns_only_to_its_verified_post
    bytes = "Synthetic held file\x00\xff".b * 30_000
    file = { "type"=>"attachment", "id"=>1, "post"=>20, "name"=>"Safe label.pdf", "file"=>Digest::SHA256.hexdigest(bytes),
      "released"=>true, "downloads"=>8,
      "source_file"=>{ "filename"=>"../Private original.pdf", "comment"=>"Earlier <private caption>", "uploaded"=>0 } }
    writer = archive
    writer.save(@history,file,bytes,91)
    writer.save(@history,file.except("source_file","downloads").merge("id"=>2),bytes,91)
    assert_equal 2, @warnings.size
    @warnings.clear
    reader = archive
    @history.post_files.each { |row| reader.register(row) if row["kind"] == BoardMove::ProtectedPostFile::HEAD }
    package = Package.new
    reader.export(package,@history,Set[91],after:100)
    assert_equal [91], @identity.primed
    assert_equal 2, package.files.size
    first, legacy = package.files
    assert_equal ["attachment", bytes, { id:101,post:91,name:"Safe label.pdf",released:false,downloads:8,
      source_file:file["source_file"] }], first
    assert_equal ["attachment", bytes, { id:102,post:91,name:"Safe label.pdf",released:false,downloads:0 }], legacy
    assert_empty @warnings

    @identity.valid = false
    package = Package.new
    reader.export(package,@history,Set[91],after:100)
    assert_empty package.files
    assert_equal 2,@warnings.size
    @warnings.each do |kind,_,reason|
      assert_equal "attachment",kind
      refute_includes reason,"Private original"
      refute_includes reason,"private caption"
    end
    @warnings.clear
    @identity.valid = true
    package = Package.new
    reader.export(package,@history,Set.new,after:100)
    assert_empty package.files
    assert_equal 2,@warnings.size

    ENV["PRESERVE_POST_FILES"]="no"
    disabled = archive
    @history.post_files.each { |row| disabled.register(row) if row["kind"] == BoardMove::ProtectedPostFile::HEAD }
    package = Package.new
    disabled.export(package,@history,Set[91],after:100)
    assert_empty package.files
  end
end
