require "test_helper"

class ClubPluginsTest < ActionDispatch::IntegrationTest
  setup do
    @owner = create_member(name: "Host", role: "owner")
    @visitor = create_member
  end

  test "owners install and manage all three included plugins using labelled entry fields" do
    sign_in(@owner)
    %w[club-diary webring club-faq].each do |slug|
      get admin_extensions_path
      assert_select "form input[name=sample][value='#{slug}']"
      post admin_extensions_path, params: { sample: slug }
      assert_redirected_to admin_extensions_path
      assert_not BoardExtension.find_by!(slug: slug).active?
    end

    faq = BoardExtension.find_by!(slug: "club-faq")
    get edit_admin_extension_path(faq)
    assert_select "label[for=club_entries_0_question]", text: "Question"
    assert_select "label[for=club_entries_0_answer]", text: "Answer"
    assert_select "input[name='club_entries[0][question]']"
    assert_select "textarea[name='club_entries[0][answer]']"
    assert_select "input[name='club_entries[0][remove]'][type=checkbox]"
    assert_select ".club-entry", count: 5

    original = faq.options.fetch("entries").first
    configure(faq, {
      "0" => original.merge("remove" => "1"),
      "2" => { "question" => "How do I join?", "answer" => "Ask the club owner.\r\nIntroduce yourself in the clubhouse." },
      "4" => { "question" => "  ", "answer" => "" }
    })
    assert_redirected_to edit_admin_extension_path(faq)
    assert_equal [{ "question" => "How do I join?", "answer" => "Ask the club owner.\nIntroduce yourself in the clubhouse." }],
      faq.reload.options.fetch("entries")

    patch admin_extension_path(faq), params: { active: "1" }
    delete session_path
    get root_path
    assert_select "#room-#{faq.id} details > summary", text: "How do I join?"
    assert_select "#room-#{faq.id} details > p", text: /Introduce yourself in the clubhouse/
    get root_path, params: { language: "es-ES" }
    assert_select "html[lang=es-ES]"
    delete session_path
    sign_in(@visitor)
    configure(faq, { "0" => { "question" => "Overwrite?", "answer" => "Unauthorised" } })
    assert_response :forbidden
    assert_equal "How do I join?", faq.reload.options.fetch("entries").first.fetch("question")
  end

  test "diary renders real dates in order and downloads an all-day event for eligible readers" do
    diary = install("club-diary", audience: "members")
    sign_in(@owner)
    get edit_admin_extension_path(diary)
    assert_select "label[for=club_entries_0_date]", text: "Date"
    assert_select "input[name='club_entries[0][date]'][type=date]"
    accents = "Encuentro, café; " + "ñ" * 36
    configure(diary, {
      "0" => { "title" => "Autumn meetup", "date" => "2028-10-29" },
      "1" => { "title" => accents, "date" => "2028-02-29", "place" => "Clubhouse \\ library", "note" => "Bring notes, please." }
    })
    assert_redirected_to edit_admin_extension_path(diary)
    diary.reload
    diary.switch!(true)
    event = diary.options.fetch("entries").last
    path = club_event_calendar_path(diary, ClubEventCalendar.key(event))
    get root_path
    assert_equal %w[2028-02-29 2028-10-29], css_select("#room-#{diary.id} time").map { |time| time["datetime"] }
    assert_select "#room-#{diary.id} a[href='#{path}']", text: "Download .ics"

    delete session_path
    get root_path
    assert_select "#room-#{diary.id}", count: 0
    get path
    assert_response :not_found

    @visitor.update!(time_zone: "Pacific/Honolulu")
    sign_in(@visitor)
    get path
    assert_response :success
    assert_equal "text/calendar", response.media_type
    assert_includes response.headers.fetch("Content-Disposition"), "club-event-2028-02-29.ics"
    assert_equal "no-store", response.headers.fetch("Cache-Control")
    calendar = response.body.dup.force_encoding("UTF-8")
    assert calendar.valid_encoding?
    assert calendar.split("\r\n").all? { |line| line.bytesize <= 75 }
    unfolded = calendar.gsub("\r\n ", "")
    assert_includes unfolded, "DTSTART;VALUE=DATE:20280229\r\n"
    assert_includes unfolded, "SUMMARY:#{accents.gsub(/[,;]/) { |character| "\\#{character}" }}\r\n"
    assert_includes unfolded, "LOCATION:Clubhouse \\\\ library\r\n"
    assert_includes unfolded, "DESCRIPTION:Bring notes\\, please.\r\n"
    assert_match(/\r\nUID:[a-f0-9]{64}@rubyboard\r\n/, unfolded)

    diary.switch!(false)
    get path
    assert_response :not_found
  end

  test "a blank address book cannot be published, including when removing the final link" do
    webring = install("webring")
    sign_in(@owner)
    patch admin_extension_path(webring), params: { active: "1" }
    assert_response :unprocessable_content
    assert_not webring.reload.active?
    assert_select "a[href=?]", edit_admin_extension_path(webring, anchor: "club-entry-heading")
    configure(webring, { "0" => { "name" => "Ruby", "url" => "https://www.ruby-lang.org/" } })
    webring.reload.switch!(true)
    configure(webring, { "0" => { "remove" => "1" } })
    assert_response :unprocessable_content
    assert_equal 1, webring.reload.options["entries"].size
    webring.switch!(false)
    configure(webring, { "0" => { "remove" => "1" } })
    assert_empty webring.reload.options["entries"]
  end

  test "invalid diary dates cannot replace saved settings" do
    diary = install("club-diary")
    sign_in(@owner)
    configure(diary, { "0" => { "title" => "Meetup", "date" => "2027-02-29" } })
    assert_response :unprocessable_content
    assert_select "#submission-error", text: "Choose a valid calendar date for entry 1."
    assert_select "input[name='club_entries[0][title]'][value='Meetup']"
    assert_empty diary.reload.options.fetch("entries")
  end

  test "webring accepts an HTTPS DNS destination and rejects disguised links and extra entries" do
    webring = install("webring")
    sign_in(@owner)
    valid = { "name" => "Workshop forum", "url" => "https://workshop.example.test/boards?q=hand%20tools#topics",
      "description" => "Fabrication & tools" }
    configure(webring, { "0" => valid })
    assert_redirected_to edit_admin_extension_path(webring)
    webring.reload
    webring.switch!(true)
    get root_path
    assert_select "#room-#{webring.id} a[rel='external noreferrer']", text: valid.fetch("name") do |links|
      assert_equal valid.fetch("url"), links.first["href"]
    end
    assert_select "#room-#{webring.id} .club-site-domain", text: "workshop.example.test"

    [
      "javascript:alert(1)", "//workshop.example.test", "http://workshop.example.test", "https:///workshop.example.test",
      "https://workshop.example.test@example.test", "https://@example.test", "https://workshop.example.test:8080",
      "https://workshop.example.test\\@example.test", "https://127.0.0.1", "https://[::1]",
      "https://2130706433", "https://example.test/%0D%0A", "https://workshop.example.test%2Fevil.test",
      "https://example.test/a b", "https://example.test/%ZZ"
    ].each do |url|
      configure(webring, { "0" => valid.merge("url" => url) })
      assert_response :unprocessable_content, url
      assert_equal [valid], webring.reload.options.fetch("entries")
    end

    configure(webring, (0..5).to_h { |position| [position.to_s, valid] })
    assert_response :unprocessable_content
    assert_equal [valid], webring.reload.options.fetch("entries")
  end

  test "package uploads validate the bounded plain-text schemas and keep entries exclusive to the club components" do
    manifest = JSON.parse(BoardExtension.sample("club-faq"))
    entries = manifest.fetch("options").fetch("entries")
    unsafe_entries = [
      entries + entries,
      [{ "question" => "Test", "answer" => "<script>unsafe()</script>" }],
      [{ "question" => "Test", "answer" => "answer", "script" => "unsafe()" }],
      [{ "question" => { "html" => "Test" }, "answer" => "answer" }],
      [{ "question" => "Test" }],
      [{ "question" => " ", "answer" => "answer" }]
    ]
    unsafe_entries.each do |bad_entries|
      bad_manifest = manifest.merge("options" => manifest["options"].merge("entries" => bad_entries))
      assert_raises(BoardExtension::Invalid) { BoardExtension.install!(bad_manifest.to_json) }
    end
    assert_raises(BoardExtension::Invalid) { BoardExtension.install!(manifest.merge("api" => 1).to_json) }
    notice = JSON.parse(BoardExtension.sample("meetup"))
    notice.fetch("options")["entries"] = []
    assert_raises(BoardExtension::Invalid) { BoardExtension.install!(notice.to_json) }
  end

  private

  def install(slug, **options)
    manifest = JSON.parse(BoardExtension.sample(slug))
    manifest.fetch("options").merge!(options.stringify_keys)
    BoardExtension.install!(manifest.to_json)
  end

  def configure(package, rows)
    patch configure_admin_extension_path(package), params: {
      revision: package.revision,
      extension_settings: { heading: package.options.fetch("heading") },
      club_entries: rows
    }
  end
end
