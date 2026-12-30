require "test_helper"

class HistoricalTitlesTest < ActionDispatch::IntegrationTest
  setup do
    @name = "Voyages " + "é" * 100
    @category = "Estaciones " + "旅" * 100
    @description = "Cámaras y fotografías. " * 40
    @title = "春" * 255
  end

  test "long native headings survive staging, staff changes and a second export" do
    Dir.mktmpdir do |dir|
      source = Pathname.new(dir).realpath
      write_board(source)
      trial = BoardMove::Import.new(source, source: "photos")
      trial.run
      BoardMove::StagedImport.new(source, source: "photos").resume!(apply: trial.approval, batch_size: 1)
      forum = Forum.find_by!(name: @name)
      assert_equal @category, forum.category.name
      assert_equal @description, forum.description
      topic = forum.topics.sole
      assert_equal @title, topic.title
      assert_equal 255, topic.title_limit
      topic.update!(locked: true)
      forum.update!(access_mode: "members")
      forum.category.update!(icon: "gem")
      second = source.join("copy").tap { |path| path.mkdir(0o700) }
      BoardMove::Export.run(second)
      copy = BoardMove::Import.new(second, source: "second")
      copy.run
      BoardMove::Import.new(second, source: "second").run(apply: copy.approval)
      assert_equal 2, Topic.where(title: @title, locked: true).count
      assert_equal 2, Forum.where(name: @name, description: @description).count
      assert_equal 2, Category.where(name: @category).count
      topic.update!(title: "Spring")
      assert_not topic.update(title: "x" * 121)
      assert_not forum.update(name: @name + "!")
      assert_not forum.update(description: @description + "!")
    end
  end

  test "limits remain strict for web imports, new topics and oversized private moves" do
    Dir.mktmpdir do |dir|
      source = Pathname.new(dir).realpath
      @title = "x" * 256
      write_board(source)
      assert_no_difference ["Forum.count", "Member.count", "Post.count"] do
        assert_raises(BoardTransfer::Invalid) { BoardMove::Import.new(source, source: "photos").run }
        assert_raises(BoardTransfer::Invalid) do
          BoardTransfer::Import.new(source.join("discussions.jsonl"), source: "photos").run
        end
      end
      assert_not Category.new(name: @category).valid?
      section = Category.create!(name: "Album")
      assert_not section.forums.new(name: @name).valid?
      assert_not section.forums.new(name: "Travel", description: @description).valid?
      assert_not section.forums.create!(name: "Travel").topics.new(title: "x" * 121).valid?
    end
  end

  private

  def write_board(directory)
    stamp = 5.years.ago.to_i
    BoardMove::Package.new(directory).write("phpbb33") do |out|
      BoardTransfer.new_file(out.discussions) do |file|
        writer = BoardTransfer::Writer.new(file, "phpbb33")
        writer.add("forum", id: 1, name: @name)
        writer.add("topic", id: 1, title: @title, pinned: false, locked: false)
        writer.add("post", id: 1, name: "Guide", author: 1, time: stamp, body: "A film camera")
        writer.finish
      end
      out.add("section", id: 1, name: @category, position: 1)
      out.add("branch", id: 1, section: 1, parent: 0, position: 1, description: @description, access: "staff")
      out.add("member", id: 1, name: "Guide", time: stamp, signature: "", status: "active")
    end
  end
end
