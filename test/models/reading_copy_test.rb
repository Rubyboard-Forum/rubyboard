require "test_helper"

class ReadingCopyTest < ActiveSupport::TestCase
  setup do
    @reader = PersonalArchive::ReadingCopy.new(locale: "en", board: "A & B", name: "June")
  end

  teardown { @reader.close }

  test "group links go to the right page even across a page break" do
    100.times { |id| @reader.add(:posts, Time.utc(2020, 3), "Trip #{id}", "Entry #{id}") }
    @reader.add(:messages, Time.utc(2020, 4), "From Tom", "A note")
    pages = read_pages
    first = pages.fetch("index.html")
    second = pages.fetch("writing-2.html")
    assert_equal 100, first.css("article").size
    assert_equal "writing-2.html", first.at_css("a[rel=next]")["href"]
    assert_equal "writing-2.html#messages", first.at_css("a[href$='#messages']")["href"]
    assert_equal "index.html", second.at_css("a[rel=prev]")["href"]
    assert_equal "Private messages", second.at_css("h2#messages").text
    assert_equal "A note", second.at_css(".text").text
    assert_equal "Entry 99", first.css("article .text").last.text
    assert_empty second.css("a[rel=next]")
  end

  test "large imported text starts a new page without splitting a post" do
    paragraph = "música " * 70_000
    2.times { |id| @reader.add(:posts, Time.utc(2026), "Album #{id}", paragraph) }
    first, last = read_pages.values
    assert_equal paragraph, first.at_css(".text").text
    assert_equal paragraph, last.at_css(".text").text
    assert_equal "index.html#posts", last.at_css("a[href$='#posts']")["href"]
  end

  test "a member with no writing gets a usable index" do
    page = read_pages.fetch("index.html")
    assert_includes page.text, "There are no posts"
    assert_includes page.at_css("title").text, "A & B"
    assert_empty page.css("nav")
  end

  private

  def read_pages
    bytes = Zip::OutputStream.write_buffer { |zip| @reader.write_to(zip) }
    Zip::File.open_buffer(bytes) do |zip|
      return zip.to_h { |entry| [entry.name, Nokogiri::HTML5(entry.get_input_stream.read.force_encoding("UTF-8"))] }
    end
  end
end
