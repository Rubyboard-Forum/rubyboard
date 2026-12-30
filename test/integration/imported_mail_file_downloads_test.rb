require "test_helper"

class ImportedMailFileDownloadsTest < ActionDispatch::IntegrationTest
  setup do
    @reader = create_member
    @sender = create_member(name: "Writer")
    @letter = letter
    @copy = @letter.recipients.create!(member: @reader, kept: true, blind: true, via_group: true, opened: false, inbox: false)
    @letter.address_groups.create!(group: Group.create!(name: "Club"), name: "Old club", blind: true)
    folder = ImportedMailFolder.create!(member: @reader, name: "Old camera")
    @letter.filings.create!(imported_mail_folder: folder, sent: false)
    @bytes = "\x00\xFF\x80old film\r\n".b
    @file = release(@letter, "Photo <1>.jpg", @bytes, comment: "<i>Original</i>")
    @url = imported_message_mail_file_path(@letter, @file)
  end

  test "a retained delivery can download the exact file without opening the letter or exposing the header" do
    get @url
    assert_redirected_to new_session_path
    sign_in(@reader)
    get @url
    assert_response :ok
    assert_equal @bytes, response.body.b
    assert_equal "application/octet-stream", response.media_type
    assert_includes response.headers["Content-Disposition"], "attachment-#{@file.id}.bin"
    assert_not_includes response.headers["Content-Disposition"], "Photo"
    assert_includes response.headers["Cache-Control"], "no-store"
    assert_equal "same-origin", response.headers["Cross-Origin-Resource-Policy"]
    assert_equal "nosniff", response.headers["X-Content-Type-Options"]
    assert_includes response.headers["Content-Security-Policy"], "sandbox"
    assert_not @copy.reload.opened?

    get imported_message_path(@letter)
    assert_response :ok
    assert_select "a[download][href=?] bdi", @url, text: "Photo <1>.jpg"
    assert_includes response.body, "&lt;i&gt;Original&lt;/i&gt;"
    assert_not_includes response.body, "Old club"
    assert @copy.reload.opened?
    get imported_message_mail_file_path(letter, @file)
    assert_response :not_found

    @file.update!(released_at: nil)
    get @url
    assert_response :not_found
    get imported_message_path(@letter)
    assert_select ".post-attachments", count: 0
    assert_not_includes response.body, "Original"
    assert_empty mail_files(download)
  end

  test "owner status, current group membership, discarded delivery and a sender without a retained copy grant no access" do
    owner = create_member(name: "BoardOwner", role: "owner")
    @letter.address_groups.sole.group.members << owner
    discarded = create_member(name: "Former")
    @letter.recipients.create!(member: discarded, kept: false, blind: false, opened: false)
    [owner, discarded].each do |member|
      sign_in(member)
      get @url
      assert_response :not_found
      assert_no_files(download)
      delete session_path
    end
    missing = letter(sent: false)
    missing.recipients.create!(member: @reader, kept: true, blind: false, opened: false)
    lost = release(missing, "lost.zip", "discarded")
    sign_in(@sender)
    get imported_message_mail_file_path(missing, lost)
    assert_response :not_found
    get @url
    assert_response :ok
    assert_equal @bytes, response.body.b
    assert_equal [@file.id], mail_files(download).pluck("id")
  end

  test "ignored mail hides the file until shown and keeps the recipient's private download" do
    @reader.update!(locale: "es-ES")
    ConversationIgnore.create!(member: @reader, peer: @sender)
    sign_in(@reader)
    get imported_message_path(@letter)
    assert_select "a[href=?]", @url, count: 0
    assert_not_includes response.body, "Photo"
    get imported_message_path(@letter, show_once: 1)
    assert_select "a[href=?]", @url
    assert_includes response.body, "Analiza los archivos adjuntos"
    zip = download
    assert_equal @bytes, zip.fetch("private-files/#{@file.id}.bin").b
    assert_not_includes zip.fetch("data.jsonl"), "Old club"
  end

  test "the ZIP lists a released file once on a self delivery, with no evidence of held files" do
    @letter.recipients.create!(member: @sender, kept: true, blind: true, via_group: true, opened: false)
    ImportedMailFile.hold!(message: @letter, name: "Hidden.pdf", bytes: "secret bytes", comment: "secret comment")
    sign_in(@sender)
    zip = download
    assert_equal ["private-files/#{@file.id}.bin"], zip.keys.grep(%r{\Aprivate-files/})
    row = mail_files(zip).sole
    assert_equal [@file.id, @letter.id, @bytes.bytesize, Digest::SHA256.hexdigest(@bytes), true],
      row.values_at("id", "imported_message_id", "byte_size", "sha256", "included")
    assert_equal ["Photo <1>.jpg", "<i>Original</i>"], row.values_at("name", "comment")
    refute_match(/Hidden.pdf|secret bytes|secret comment|Old camera/, zip.values.join.b)
  end

  test "a file damaged after release cannot be downloaded and does not cost the reader the rest of the ZIP" do
    ImportedMailFile.where(id: @file.id).update_all("encoded_data = 'broken ciphertext'")
    sign_in(@reader)
    get @url
    assert_response :not_found
    zip = download
    assert_not zip.key?("private-files/#{@file.id}.bin")
    assert_includes zip.fetch("Start here.txt"), "private-files/#{@file.id}.bin"
    assert_includes zip.fetch("My writing.txt"), "Camera notes"
    assert_equal false, mail_files(zip).sole.fetch("included")
  end

  test "an unreadable filename leaves the letter and other attachments intact" do
    other = release(@letter, "Still here.txt", "a spare copy")
    ImportedMailFile.where(id: @file.id).update_all("name = 'broken ciphertext'")
    sign_in(@reader)
    get imported_message_path(@letter)
    assert_response :ok
    assert_includes response.body, "Camera notes"
    assert_includes response.body, "An attachment could not be read"
    assert_select "a[href=?]", @url, count: 0
    assert_select "a[href=?]", imported_message_mail_file_path(@letter, other)
    get @url
    assert_response :not_found
    zip = download
    assert_equal "a spare copy", zip.fetch("private-files/#{other.id}.bin")
    assert_not zip.key?("private-files/#{@file.id}.bin")
    assert_equal [false, true], mail_files(zip).pluck("included")
  end

  test "letters, files and labels use the same cutoff even when the offline ZIP crosses expiry" do
    sign_in(@reader)
    observer = lambda do |*args|
      travel_to(@letter.expires_at + 1.second) if args.last[:class_name] == "ImportedMailFile"
    end
    ActiveSupport::Notifications.subscribed(observer, "instantiation.active_record") do
      archive = PersonalArchive.new(@reader).build
      zip = unpack(archive.read)
      assert_equal @bytes, zip.fetch("private-files/#{@file.id}.bin").b
      assert_equal [@file.id], mail_files(zip).pluck("id")
      row = records(zip, "imported_mail").sole
      assert_equal [["Old camera"], false], row.values_at("labels", "inbox")
    ensure
      archive&.close
    end
    assert @letter.expires_at.past?
    get @url
    assert_response :not_found
    assert_no_files(download)
    assert ImportedMailFile.exists?(@file.id)
  ensure
    travel_back
  end

  private

  def letter(sent: true)
    ImportedMessage.create!(sender: @sender, sent_copy: sent, body: "Camera notes", expires_at: 5.minutes.from_now)
  end

  def release(letter, name, bytes, comment: nil)
    file = ImportedMailFile.hold!(message: letter, name: name, bytes: bytes, comment: comment)
    file.update!(released_at: Time.current)
    file
  end

  def download
    post personal_export_path, params: { current_password: "correct horse battery staple" }
    assert_response :success
    unpack(response.body)
  end

  def unpack(bytes)
    Zip::File.open_buffer(StringIO.new(bytes.b)) do |zip|
      return zip.to_h { |entry| [entry.name, entry.get_input_stream.read] }
    end
  end

  def records(zip, type)
    zip.fetch("data.jsonl").lines.map { |line| JSON.parse(line) }.select { |row| row["type"] == type }
  end

  def mail_files(zip) = records(zip, "mail_file")

  def assert_no_files(zip)
    assert_empty mail_files(zip)
    assert_empty zip.keys.grep(%r{\Aprivate-files/})
    assert_not_includes zip.fetch("data.jsonl"), "Photo"
  end
end
