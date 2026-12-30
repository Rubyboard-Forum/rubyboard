require "test_helper"

class SpanishPrivateAccountTest < ActionDispatch::IntegrationTest
  setup do
    @owner = create_member(name: "Host", role: "owner", locale: "es-ES")
    @reader = create_member(name: "Reader", locale: "es-ES")
    @sender = create_member(name: "Sender")
    @password = "correct horse battery staple"
  end

  test "guest claim copy is Spanish without changing the imported language or exposing identity on failure" do
    member = Member.create!(name: "archive_1", suspended_at: Time.current, locale: "en-GB")
    identity = ArchiveIdentity.create!(member: member, status: "active", contact: @sender.email)
    ImportReference.create!(kind: "author", source: "club", original_id: 47, local_id: member.id)
    code = identity.issue!(@owner, @password)

    get new_archive_claim_path(language: "es-ES")
    assert_response :ok
    assert_select "html[lang='es-ES']"
    assert_select "h1", "Reclamar una cuenta importada"
    assert_select ".account-language a[lang='es-ES'][aria-current='true']"
    assert_select "label[for=claim_code]", "Código de un solo uso"
    assert_select "label[for=password]", "Nueva contraseña"
    assert_select "input[value='Restaurar mi cuenta']"
    post archive_claim_path, params: { claim_code: code, password: @password, password_confirmation: "mismatch" }
    assert_response :unprocessable_content
    assert_includes response.body, "Comprueba el código y que las contraseñas coincidan."
    assert_not_includes response.body, member.name
    assert_not_includes response.body, @sender.email
    refute member.reload.login_allowed?
    post archive_claim_path, params: { claim_code: code, password: @password, password_confirmation: @password }
    assert_redirected_to new_session_path
    assert_equal "Cuenta restaurada. Inicia sesión como #{member.name} y guarda tus códigos de recuperación.", flash[:notice]
    assert member.reload.login_allowed?
    assert_equal "en-GB", member.locale
    assert_nil identity.reload.contact
  end

  test "Spanish compose assistance, block controls and delivery failures respect current access" do
    sign_in(@reader)
    get new_conversation_path
    assert_response :ok
    assert_select "html[lang='es-ES']"
    assert_includes response.body, "¿No estás seguro del nombre?"
    assert_select ".message-note a[href=?]", members_path, text: "Buscar un miembro"
    post conversations_path, params: { recipient_id: @sender.id, body: "Texto", submission_key: "invalid" }
    assert_response :unprocessable_content
    assert_includes response.body, "Clave de envío no es válida."
    assert_empty PrivateMessage.all

    get message_blocks_path
    assert_response :ok
    assert_includes response.body, "Al bloquear a otro miembro"
    assert_includes response.body, "Ignorar mensajes"
    post message_blocks_path, params: { blocked_name: @reader.name }
    assert_redirected_to message_blocks_path
    assert_equal "Introduce el nombre de otro miembro.", flash[:alert]
    post message_blocks_path, params: { blocked_name: @sender.name }
    assert_redirected_to message_blocks_path
    assert_equal "Mensajes bloqueados.", flash[:notice]
    assert MessageBlock.exists?(member: @reader, blocked: @sender)
    get new_conversation_path(recipient_id: @sender.id)
    assert_includes response.body, "Has bloqueado los mensajes con este miembro."
    assert_select "textarea[name=body]", count: 0

    assert_no_difference "PrivateMessage.count" do
      post conversations_path, params: { recipient_id: @sender.id, body: "Blocked", submission_key: SecureRandom.hex(16) }
      assert_response :unprocessable_content
    end
    delete message_block_path(@sender)
    assert_redirected_to message_blocks_path
    assert_equal "Bloqueo eliminado.", flash[:notice]
    refute MessageBlock.exists?(member: @reader, blocked: @sender)
    assert_empty ActionMailer::Base.deliveries
  end

  test "Spanish independent report queue shows localized actions and retains participant privacy" do
    message = PrivateMessage.deliver!(@sender, @reader.id, body: "Private <sample>", key: SecureRandom.hex(16))

    sign_in(@reader)
    post message_reports_path, params: { message_id: message.id, category: "harassment" }
    assert_response :see_other
    report = MessageReport.sole
    post message_reports_path, params: { message_id: message.id, category: "harassment" }
    assert_response :unprocessable_content
    assert_includes response.body, "Ya has denunciado ese mensaje."

    travel 84.days do
      sign_in(@reader)
      get conversations_path
      assert_select "a[href=?]", mine_message_reports_path,
        text: "1 denuncia de mensajes abierta caduca en los próximos siete días"
      get mine_message_reports_path
      assert_includes response.body, "Esta denuncia caduca en menos de siete días."
      assert_not_includes response.body, message.body
      get message_report_path(report)
      assert_response :forbidden

      staff = open_session
      staff.sign_in(@owner)
      staff.get conversations_path
      staff.assert_select "a[href=?]", message_reports_path, text: "Denuncias de mensajes (1)"
      staff.get message_reports_path
      staff.assert_response :ok
      staff.assert_select "h1", "Denuncias de mensajes"
      staff.assert_select "a[href=?]", message_report_path(report), text: "N.º #{report.id} · Acoso"
      staff.assert_includes staff.response.body, "#{@reader.name} ha denunciado a #{@sender.name}"
      staff.assert_includes staff.response.body, "Revisar antes de que caduque"
      staff.get message_report_path(report)
      staff.assert_select "h1", "Denuncia de mensaje n.º #{report.id}"
      staff.assert_select "option[value=handled]", "Resuelta"
      staff.assert_select "option[value=dismissed]", "Desestimada"
      staff.assert_select "input[value='Cerrar denuncia']"
      staff.assert_includes staff.response.body, "Revisa esta denuncia antes de que caduque."
      staff.assert_select ".private-body", message.body
      staff.assert_select ".private-body sample", count: 0
      staff.patch message_report_path(report), params: { outcome: "invalid" }
      staff.assert_redirected_to message_report_path(report)
      staff.assert_equal "Elige un resultado.", staff.flash[:alert]
      staff.patch message_report_path(report), params: { outcome: "handled" }
      staff.assert_redirected_to message_reports_path
      staff.assert_equal "Denuncia de mensaje cerrada.", staff.flash[:notice]
      staff.get message_reports_path(queue: "closed")
      staff.assert_select "a[href=?]", message_report_path(report)
      staff.get message_report_path(report)
      staff.assert_includes staff.response.body, "Resuelta por #{@owner.name}"
      assert_equal "handled", report.reload.outcome

      get mine_message_reports_path
      assert_includes response.body, "Resuelta"
      assert_not_includes response.body, message.body
      assert_empty ActionMailer::Base.deliveries
    end
  end

  test "Spanish no-reviewer denial offers independent contact without submitting anything" do
    message = PrivateMessage.deliver!(@owner, @reader.id, body: "Owner message", key: SecureRandom.hex(16))
    BoardSetting.current.update!(abuse_contact_email: "safety@example.test")
    sign_in(@reader)
    get new_message_report_path(message_id: message.id)
    assert_response :ok
    assert_select "a[href='mailto:safety@example.test']"
    assert_select "input[value='Enviar denuncia']", count: 0

    assert_no_difference "MessageReport.count" do
      post message_reports_path, params: { message_id: message.id, category: "harassment" }
      assert_response :unprocessable_content
      assert_includes response.body, "Ningún propietario independiente puede revisar esta denuncia."
      assert_select "a[href='mailto:safety@example.test']"
    end
    assert_empty ActionMailer::Base.deliveries
  end

  test "a Spanish personal download uses the same protected archive and file names" do
    forum = Forum.create!(category: Category.create!(name: "Club"), name: "Discussion")
    forum.start_topic(@reader, "Ruta", "Nuestro paseo por la sierra")
    PrivateMessage.deliver!(@sender, @reader.id, body: "Mensaje para Reader", key: SecureRandom.hex(16))
    PrivateMessage.deliver!(@sender, @owner.id, body: "Unrelated private note", key: SecureRandom.hex(16))

    sign_in(@reader)
    get personal_export_path
    assert_response :ok
    assert_select "html[lang='es-ES']"
    assert_select "h1", "Descargar tus datos"
    assert_select "label[for=current_password]", "Confirma tu contraseña"
    assert_select "input[value='Descargar mi ZIP']"
    assert_select "summary", "¿Qué incluye el ZIP y qué queda fuera?"
    assert_includes response.body, "Start here.txt"
    post personal_export_path, params: { current_password: "invalid" }
    assert_response :unprocessable_content
    assert_includes response.body, "Comprueba tu contraseña actual."
    assert_select "details[open]"

    post personal_export_path, params: { member_id: @owner.id, current_password: @password }
    assert_response :success
    assert_equal "application/zip", response.media_type
    assert_includes response.headers["Cache-Control"], "no-store"
    Zip::File.open_buffer(StringIO.new(response.body.b)) do |zip|
      entries = zip.to_h { |entry| [entry.name, entry.get_input_stream.read.dup.force_encoding("UTF-8")] }
      assert entries.key?("Start here.txt")
      assert_includes entries.fetch("My writing.txt"), "Nuestro paseo por la sierra"
      assert_includes entries.fetch("data.jsonl"), "Mensaje para Reader"
      assert_not_includes entries.values.join, "Unrelated private note"
    end
  end
end
