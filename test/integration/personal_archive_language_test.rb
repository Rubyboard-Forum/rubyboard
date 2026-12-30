require "test_helper"

class PersonalArchiveLanguageTest < ActionDispatch::IntegrationTest
  setup do
    @member = create_member(name: "Marta", locale: "es-ES")
    @peer = create_member(name: "Luis")
    @forum = Category.create!(name: "Club").forums.create!(name: "Taller")
  end

  test "operator and member downloads use the account language and leave file names, JSON and UTC intact" do
    topic = @forum.start_topic(@member, "Montaña", "Una excursión")
    Draft.create!(member: @member, destination: topic, body: "Sin terminar", version: "version", submission_key: "draft")
    PrivateMessage.deliver!(@peer, @member.id, body: "Hola", key: SecureRandom.hex(16))
    ImportedMailDraft.create!(member: @member, body: "Correo pendiente", subject: "Ruta",
      addresses: { to: [@peer.id], bcc: [] }.to_json, expires_at: 1.day.from_now)
    inbound = ImportedMessage.create!(sender: @peer, sent_copy: true, body: "Grupo privado", expires_at: 1.day.from_now)
    inbound.recipients.create!(member: @member, kept: true, opened: true, blind: true, via_group: true)
    inbound.address_groups.create!(name: "Hidden group", blind: true)
    sent = ImportedMessage.create!(sender: @member, sent_copy: true, body: "Salida", expires_at: 1.day.from_now)
    sent.recipients.create!(member: @peer, kept: true, opened: false, blind: true)
    sent.address_groups.create!(name: "Club", blind: true)
    offline = I18n.with_locale(:en) { operator_zip }
    sign_in(@member)
    post personal_export_path, params: { current_password: "correct horse battery staple" }
    assert_response :success
    online = unzip(StringIO.new(response.body.b))
    assert_equal offline.fetch("data.jsonl"), online.fetch("data.jsonl")
    assert_equal offline.fetch("My writing.txt"), online.fetch("My writing.txt")
    [offline, online].each do |entries|
      assert_equal ["My writing.txt", "Start here.txt", "data.jsonl", "profile.json", "index.html"].sort, entries.keys.sort
      html = entries.fetch("index.html")
      assert_includes html, 'lang="es-ES"'
      assert_includes html, 'Mensajes privados'
      assert_includes html, 'Una excursión'
      assert_includes html, 'Borrador sin enviar'
      guide = entries.fetch("Start here.txt")
      assert_includes guide, "Cuenta de RubyBoard de Marta"
      assert_includes guide, "privada y no está cifrada"
      assert_match(/Fecha de descarga en UTC · \d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ/, guide)
      writing = entries.fetch("My writing.txt")
      assert_includes writing, "Tus mensajes y conversaciones"
      assert_includes writing, "Taller · Montaña · Mensaje n.º #{topic.posts.first.id}"
      assert_includes writing, "Borrador · Taller · Montaña"
      assert_includes writing, "Borrador sin enviar · Ruta"
      assert_includes writing, "De Luis para Marta\nHola"
      assert_includes writing, "De Luis para Marta (a través de un grupo)"
      assert_includes writing, "De Marta para Cco Luis, Cco Grupo: Club"
      refute_includes entries.values.join, "Hidden group"
      assert_equal "es-ES", JSON.parse(entries.fetch("profile.json"))["locale"]
      row = rows(entries).find { |item| item["type"] == "post" }
      assert_equal topic.posts.first.created_at.utc.iso8601(6), row["created_at"]
    end
    @member.update!(locale: "en-GB")
    english = I18n.with_locale(:"es-ES") { operator_zip }
    assert_equal offline.fetch("data.jsonl"), english.fetch("data.jsonl")
    assert_includes english.fetch("My writing.txt"), "Luis to Marta (via group)"
    assert_includes english.fetch("Start here.txt"), "This copy is private and unencrypted."
  end

  test "both formats include only my pending source and lose the body along with access" do
    submission = { title: "Escapada", body: "[b]Sábado[/b]", markup: "bbcode",
      poll_question: "¿Cuándo?", poll_options: "Mañana\nTarde", poll_days: "2" }
    held = PostReview.create!(member: @member, forum: @forum, submission_key: SecureRandom.uuid,
      payload: submission.to_json, spam_signal: "hidden signal")
    PostReview.create!(member: @peer, forum: @forum, submission_key: SecureRandom.uuid,
      payload: { body: "Someone else's text" }.to_json)
    archive = operator_zip
    writing = archive.fetch("My writing.txt")
    assert_includes writing, "Pendiente de revisión · Envío n.º #{held.id} · Taller · Escapada"
    assert_includes writing, "[b]Sábado[/b]\nEncuesta: ¿Cuándo?\nMañana\nTarde\nDías de votación: 2"
    assert_equal submission.stringify_keys, rows(archive).find { |r| r["type"] == "pending" }.fetch("submission")
    refute_match(/hidden signal|Someone else's text|#{held.submission_key}/, archive.values.join)

    @forum.update!(access_mode: "staff")
    private_zip = operator_zip
    refute_match(/Escapada|Sábado|Cuándo|Taller|Mañana|Someone else's text/, private_zip.values.join)
    assert_nil rows(private_zip).find { |r| r["type"] == "pending" }
    receipt = rows(private_zip).find { |r| r["type"] == "submission_receipt" }
    assert_equal [held.id, "pending"], receipt.values_at("id", "status")
    held.withdraw!(@member)
    @forum.update!(access_mode: "public")
    refute_includes operator_zip.values.join, "Sábado"
  end

  private

  def rows(entries)
    entries.fetch("data.jsonl").lines.map { |line| JSON.parse(line) }
  end

  def operator_zip
    file = PersonalArchive.new(@member).build
    unzip(StringIO.new(file.read))
  ensure
    file&.close
  end

  def unzip(stream)
    Zip::File.open_buffer(stream) do |zip|
      return zip.to_h { |entry| [entry.name, entry.get_input_stream.read.dup.force_encoding("UTF-8")] }
    end
  end
end
