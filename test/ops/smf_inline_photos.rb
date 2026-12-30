#!/usr/bin/env ruby
# Use a freshly initialized native SMF 2.0 or 2.1 disposable installer schema.
# No files are created and all synthetic database fixtures are rolled back.
require "trilogy"
require "open3"
require "securerandom"
require_relative "../../lib/board_transfer"
require_relative "../../lib/board_transfer/database"
require_relative "../../lib/board_transfer/source"
require_relative "../../lib/board_transfer/target"
require_relative "../../lib/board_move"
require_relative "../../lib/board_move/smf_inline_photos"

engine = ARGV.fetch(0)
abort "Use a fresh disposable SMF installer schema" unless ENV["DISPOSABLE_TEST"] == "yes" && %w[smf20 smf21].include?(engine)
connection = Trilogy.new(socket: ENV.fetch("DB_SOCKET"), database: ENV.fetch("DB_NAME"), username: ENV.fetch("DB_USER"),
  password: (File.read(ENV["DB_PASSWORD_FILE"]).chomp if ENV["DB_PASSWORD_FILE"]), encoding: "utf8mb4")
db = BoardTransfer::Database.new(connection, ENV.fetch("PREFIX"))

def check(value, message)
  raise message unless value
end

begin
  version = db.query("SELECT value FROM {prefix}settings WHERE variable='smfVersion'").rows.dig(0, 0)
  check(version.start_with?(engine == "smf21" ? "2.1." : "2.0."), "Wrong native version")
  check(db.query("SELECT COUNT(*) FROM {prefix}attachments").rows == [[0]], "Use an empty synthetic attachment store")
  db.require_transactional!(%w[messages attachments settings])
  original = db.query("SELECT id_msg,body FROM {prefix}messages ORDER BY id_msg").rows
  db.snapshot(write: true, commit: false) do
    board, topic = db.query("SELECT id_board,id_topic FROM {prefix}topics ORDER BY id_topic LIMIT 1").rows.fetch(0)
    seed_post = -> { db.insert("messages", id_topic: topic, id_board: board, subject: "Inline photo fixture", body: "", approved: 1) }
    post, foreign_post = seed_post.call, seed_post.call
    attach = ->(owner, filename, **fields) do
      db.insert("attachments", id_msg: owner, id_folder: 1, filename: filename, file_hash: SecureRandom.hex(20), fileext: "jpg",
        mime_type: "image/jpeg", size: 120, width: 64, height: 48, approved: 1, **fields)
    end
    first = attach.call(post, "Café &amp; camera.jpg")
    second = attach.call(post, "Second.jpg")
    foreign = attach.call(foreign_post, "Foreign.jpg")
    held = attach.call(post, "Held.jpg", approved: 0)
    document = attach.call(post, "Document.txt", width: 0, height: 0, mime_type: "text/plain")
    thumbnail = attach.call(post, "Thumbnail.jpg", attachment_type: 3)
    deliberately_forged_ids = [first, second, foreign, held, document, thumbnail]
    stamp = ->(id, caption = "") { "[attach id=#{id}]#{caption}[/attach]" }
    valid_token = stamp.call(first, "Café &amp; camera.jpg")
    resized_token = "[attach id=#{second} width=32 height=24 display=embed][/attach]"
    source = BoardTransfer::Source.new(db, engine)
    target = BoardTransfer::Target.new(db, engine, {})
    decode = ->(value) { source.send(:plain_text, value, "") }
    escape = ->(value) { target.send(:smf_body, value) }
    content = ["Café &amp; initial", valid_token, "[quote]", valid_token, "[/quote]", "[code]", valid_token, "[/code]",
      "[nobbc]", valid_token, "[/nobbc]", "Between text #{valid_token}", escape.call(valid_token), stamp.call(foreign),
      stamp.call(held), stamp.call(document), stamp.call(thumbnail), "[attach id=#{first} display=link][/attach]",
      stamp.call(first, "Custom native caption"), "[attach id=#{first} alt=Caption][/attach]", "[attach\tid=#{first}][/attach]", "[b]Ordinary formatting[/b]"]
    raw = content.join("<br>") + "<br>#{resized_token}\r<br>#{valid_token}"
    db.update("messages", "id_msg", post, body: raw)
    text = decode.call(raw)
    issues = []
    issue = ->(kind, id, reason) { issues << [kind, id, reason] }
    adapter = BoardMove::SmfInlinePhotos.new(db, engine)
    found = adapter.read(post_id: post, text: text, images: deliberately_forged_ids, issue: issue)
    if engine == "smf21"
      expected = [decode.call(valid_token), resized_token, decode.call(valid_token)]
      offsets = [text.b.index(expected[0].b), text.b.index(expected[1].b), text.b.rindex(expected[2].b)]
      check(found == offsets.zip(expected.map(&:bytesize), [first, second, first]), "Native inline placements changed or unsafe context accepted")
      check(issues.any? { |kind, id, reason| kind == "inline_photo" && id == post && reason.include?("dimensions omitted") }, "Native dimensions not reported")
    else
      check(found.empty?, "SMF 2.0 acquired a nonstock inline placement")
    end
    check(issues.any? { |kind, id, _| kind == "inline_photo" && id == post }, "Unresolved placement omitted without review")
    check(adapter.read(post_id: post, text: text + "x", images: deliberately_forged_ids, issue: issue).empty?, "Mismatched normalized body accepted")

    html_context = "<!--<br>#{valid_token}<br>-->"
    db.update("messages", "id_msg", post, body: html_context)
    check(adapter.read(post_id: post, text: decode.call(html_context), images: [first], issue: issue).empty?, "Attachment inside raw HTML context accepted")

    # Verify only literal raw BBC delimiters establish a native placement.
    escaped = escape.call(stamp.call(first))
    db.update("messages", "id_msg", post, body: escaped)
    issue_count = issues.size
    check(adapter.read(post_id: post, text: decode.call(escaped), images: [first], issue: issue).empty? && issues.size == issue_count,
      "Intentional literal attachment text acquired an inline placement")

    # Native IDs are distinct from source marker IDs; unrelated source BBC
    # and HTML remain exactly as escaped by the ordinary discussion writer.
    input = "Café & <b>literal</b> [b]literal[/b] #{stamp.call(foreign)}\n{{photo:701}}\r\nBetween\n{{photo:702}}\nLast"
    markers = %w[{{photo:701}} {{photo:702}}]
    placements = markers.zip([first, second]).map { |token, id| [input.b.index(token.b), token.bytesize, id] }
    db.update("messages", "id_msg", post, body: escape.call(input))
    fallback = adapter.write(post_id: post, text: input, placements: placements, issue: issue)
    written = db.query("SELECT body FROM {prefix}messages WHERE id_msg=#{post}").rows.dig(0, 0)
    returned = decode.call(written)
    if engine == "smf21"
      expected_raw = escape.call(input).sub(markers.first, stamp.call(first)).sub(markers.last, stamp.call(second))
      check(fallback.nil? && written == expected_raw, "Native re-projection activated unrelated markup or changed text")
      native_found = adapter.read(post_id: post, text: returned, images: [first, second], issue: issue)
      check(native_found == [first, second].map { |id| token = stamp.call(id); [returned.b.index(token.b), token.bytesize, id] }, "Native rendering placement did not round-trip")

      if ENV["SMF_ROOT"]
        columns = %w[id_attach id_msg id_folder filename file_hash filesize downloads approved topic board id_member mime_type width height id_thumb]
        native_rows = db.query(<<~SQL).rows.map { |row| columns.zip(row).to_h }
          SELECT a.id_attach,a.id_msg,a.id_folder,a.filename,a.file_hash,a.size,a.downloads,a.approved,
            m.id_topic,m.id_board,m.id_member,a.mime_type,a.width,a.height,a.id_thumb
          FROM {prefix}attachments a JOIN {prefix}messages m ON a.id_msg=m.id_msg WHERE a.id_attach IN (#{first},#{second})
        SQL
        render = ->(body, allowed) do
          output, errors, status = Open3.capture3(ENV.fetch("PHP", "php"), File.join(__dir__, "smf_inline_photos_renderer.php"), ENV.fetch("SMF_ROOT"),
            stdin_data: JSON.generate(engine: engine, body: body, board: board, allowed: allowed, attachments: native_rows))
          raise "Stock SMF renderer failed: #{errors.lines.first(5).join}" unless status.success?
          output
        end
        rendered = render.call(written, true)
        check([first, second].all? { |id| rendered.match?(/action=dlattach;(?:topic=\d+\.0;)?attach=#{id}(?:;preview)?"/) } && rendered.scan("class=\"bbc_img\"").size == 2,
          "Stock inline image renderer did not embed both same-post attachments")
        check(!rendered.match?(/;attach=#{foreign}(?:;|")/) && !rendered.include?("<b>literal</b>") && !rendered.include?("<strong>literal</strong>"),
          "Stock renderer activated unrelated source markup")
        resized = render.call(resized_token, true)
        check(resized.match?(/action=dlattach;(?:topic=\d+\.0;)?attach=#{second}(?:;preview)?;image"/) && resized.include?("class=\"bbc_img resized\""), "Stock native dimension syntax not recognized")
        captioned = render.call(valid_token, true)
        check(captioned.match?(/;attach=#{first}(?:;preview)?"/) && captioned.include?("title=\""), "Stock filename caption or native ID syntax not recognized")
        denied = render.call(written, false)
        check(!denied.include?("class=\"bbc_img\"") && !denied.include?("action=dlattach;") && denied.include?("Fixture access denied"),
          "Stock native renderer exposed photo despite denied attachment permission")
        puts "SMF #{version} stock PHP attachment/BBC renderer: native IDs, dimensions, inert unrelated text and denied permission passed"
      end

      # Inline rendering is a global native setting. Keep normal attachment
      # association and return exact fallback spans when those settings block it.
      db.query("INSERT INTO {prefix}settings (variable,value) VALUES ('disabledBBC','attach') ON DUPLICATE KEY UPDATE value='attach'")
      adapter = BoardMove::SmfInlinePhotos.new(db, engine)
      check(adapter.read(post_id: post, text: returned, images: [first, second], issue: issue).empty?, "Disabled attach BBCode acquired a native placement")
      db.update("messages", "id_msg", post, body: escape.call(input))
      fallback = adapter.write(post_id: post, text: input, placements: placements, issue: issue)
      written = db.query("SELECT body FROM {prefix}messages WHERE id_msg=#{post}").rows.dig(0, 0)
      returned = decode.call(written)
    end
    note = BoardMove::SmfInlinePhotos::FALLBACK
    expected_text = input.sub(markers.first, note).sub(markers.last, note)
    check(returned == expected_text && written == escape.call(expected_text), "Fallback readable text was lost or activated")
    check(fallback == [[expected_text.b.index(note.b), note.bytesize, first], [expected_text.b.rindex(note.b), note.bytesize, second]], "Fallback placement spanning source bytes changed")
    check(issues.any? { |_, _, reason| reason.include?("photos retained as attachments") }, "Fallback was silent")
    if engine == "smf20" && ENV["SMF_ROOT"]
      rendered, errors, status = Open3.capture3(ENV.fetch("PHP", "php"), File.join(__dir__, "smf_inline_photos_renderer.php"), ENV.fetch("SMF_ROOT"),
        stdin_data: JSON.generate(engine: engine, body: written, board: board, allowed: true, attachments: []))
      raise "Stock SMF renderer failed: #{errors.lines.first(5).join}" unless status.success?
      check(CGI.unescapeHTML(rendered).scan(note).size == 2 && !rendered.include?("action=dlattach;attach=") && !rendered.include?("<strong>literal</strong>"),
        "Historical stock renderer lost fallback text or activated unrelated markup")
      puts "SMF #{version} stock PHP BBC renderer: readable fallback with unrelated markup inert passed"
    end

    # Deliberately pass a cross-post mapping and an invalid source span to
    # make sure neither the stored markup nor fallback links acquire it.
    db.update("messages", "id_msg", post, body: escape.call(input))
    invalid = adapter.write(post_id: post, text: input, placements: [[placements.first[0], placements.first[1], foreign]], issue: issue)
    actual = decode.call(db.query("SELECT body FROM {prefix}messages WHERE id_msg=#{post}").rows.dig(0, 0))
    check(invalid.nil? && actual == input.sub(markers.first, BoardMove::SmfInlinePhotos::UNAVAILABLE), "Foreign image fallback became a valid link")
    db.update("messages", "id_msg", post, body: escape.call(input))
    adapter.write(post_id: post, text: input, placements: [[0, 4, first]], issue: issue)
    check(db.query("SELECT body FROM {prefix}messages WHERE id_msg=#{post}").rows.dig(0, 0) == escape.call(input), "Invalid source span mutated a post")
    check(db.query("SELECT COUNT(*) FROM {prefix}attachments").rows == [[6]], "Inline projection changed attachment records")
  end
  check(db.query("SELECT id_msg,body FROM {prefix}messages ORDER BY id_msg").rows == original &&
    db.query("SELECT COUNT(*) FROM {prefix}attachments").rows == [[0]], "Rollback left native inline photo data")
  puts "SMF #{version}: native standalone placement, same-post ownership, UTF-8/CRLF, inert literals, fallback spans and rollback passed"
ensure
  connection.close
end
