require "test_helper"

class SpamStaffLocaleTest < ActionDispatch::IntegrationTest
  setup do
    @owner = create_member(name: "Host", role: "owner", locale: "es-ES")
    @moderator = create_member(name: "Carmen", locale: "es-ES")
    @writer = create_member(name: "Pablo", locale: "es-ES")
    @forum = Category.create!(name: "Club").forums.create!(name: "Taller", access_mode: "public")
    @private = @forum.category.forums.create!(name: "Reservado", access_mode: "staff")
    team = Group.create!(name: "Equipo")
    team.members << @moderator
    @forum.forum_grants.create!(audience: "group", group: team, can_view: true, can_read: true, can_moderate: true)
  end

  test "Spanish moderation keeps the same scopes and event codes" do
    topic = @forum.start_topic(@writer, "Ideas", "Hola")
    event = ModerationEvent.record!(actor: @owner, action: :change_topic, target: topic, forum: @forum, reason: "Internal reason")
    hold(@private, "Fuera del foro")
    sign_in @writer
    [moderation_center_path, post_reviews_path, admin_spam_settings_path].each do |path|
      get path
      assert_response :forbidden
    end
    delete session_path
    sign_in @moderator
    get moderation_center_path
    assert_response :success
    assert_select "h1", "Centro de moderación"
    assert_select "a[href=?]", post_reviews_path, text: "Mensajes pendientes"
    assert_select "a[href=?]", message_reports_path, count: 0
    assert_select ".mod-event strong", "Modificar tema"
    assert_match(/Tema ##{topic.id}/, response.body)
    assert_equal "change_topic", event.reload.action
    assert_no_match(/Reservado|Internal reason|translation_missing/, response.body)
    get post_reviews_path
    assert_select ".pad", "No hay mensajes pendientes de revisión."
    assert_not_includes response.body, "Fuera del foro"
    get admin_spam_settings_path
    assert_response :forbidden

    delete session_path
    sign_in @owner
    get moderation_center_path
    assert_select "a[href=?]", message_reports_path, text: "Denuncias de mensajes privados"
    assert_select "a[href=?]", edit_admin_slow_mode_path(@private), text: "Modo lento"
  end

  test "moderators can review Spanish replies and topics with the original decisions and signal codes" do
    topic = @forum.start_topic(@writer, "Técnicas", "Primer mensaje")
    reply = hold(topic, "Respuesta", signal: "links")
    entry = hold(@forum, "Primer tema", signal: "phrase", author: create_member(name: "Ana"))
    hidden = hold(@private, "Texto privado", author: create_member(name: "Maria"))
    sign_in @moderator
    get post_reviews_path
    assert_select "h1", "Mensajes pendientes"
    assert_select ".review-heading", count: 2
    assert_select ".review-link[href=?]", topic_path(topic), text: "Abrir tema"
    assert_includes response.body, "Respuesta al tema n.º #{topic.id}"
    assert_includes response.body, "Límite de enlaces para miembros nuevos"
    assert_select "#batch-review button[value=approved]", "Revisar para aprobar"
    assert_select "#batch-review button[value=declined]", "Revisar para rechazar"
    assert_no_match(/Texto privado|translation_missing/, response.body)
    post selection_post_reviews_path, params: { ids: [hidden.id], decision: "approved" }
    assert_redirected_to post_reviews_path
    assert_equal "Selecciona hasta 25 mensajes pendientes de tu cola.", flash[:alert]

    post selection_post_reviews_path, params: { ids: [reply.id], decision: "approved" }
    assert_select "h1", "¿Aprobar y publicar 1 mensaje?"
    post selection_post_reviews_path, params: { ids: [reply.id, entry.id], decision: "declined" }
    assert_select "h1", "¿Rechazar 2 mensajes?"
    assert_select "input[type=submit][value=?]", "Rechazar 2 mensajes"
    assert_includes response.body, "Coincidencia con una regla de frase"
    token = css_select("input[name=token]").first["value"]
    post decide_post_reviews_path, params: { token: token, reason: "" }
    assert_equal "Indica un motivo de entre 1 y 500 caracteres. No se ha guardado ninguna decisión.", flash[:alert]
    post decide_post_reviews_path, params: { token: token, reason: "Fuera de tema" }
    assert_equal "Se han revisado 2 mensajes.", flash[:notice]
    assert_equal ["declined", "links", "Fuera de tema"], reply.reload.values_at(:decision, :spam_signal, :reason)
    assert_equal "phrase", entry.reload.spam_signal
    assert_nil hidden.reload.decision
    post decide_post_reviews_path, params: { token: token, reason: "Otra vez" }
    assert_equal "La selección ha cambiado o ha caducado. No se ha guardado ninguna decisión.", flash[:alert]
  end

  test "a single review checks the author's current access and explains the result in Spanish" do
    entry = hold(@forum, "Bienvenida")
    sign_in @moderator
    @writer.update!(suspended_at: Time.current)
    patch post_review_path(entry), params: { decision: "approved", reason: "Correcto" }
    assert_equal "Este miembro ya no puede publicar en el foro.", flash[:alert]
    assert_nil entry.reload.decision
    patch post_review_path(entry), params: { decision: "declined", reason: "Cuenta suspendida" }
    assert_equal "Se ha guardado la decisión.", flash[:notice]
    assert_equal "declined", entry.reload.decision
  end

  test "approval controls link to settings for owners and explain a read-only pause" do
    entry = hold(@forum, "Bienvenida")
    sign_in @owner
    get admin_board_settings_path(anchor: "posting-controls")
    assert_select "#posting-controls a[href=?]", post_reviews_path, "Mensajes pendientes"
    get post_reviews_path
    assert_select "a[href=?]", admin_board_settings_path(anchor: "posting-controls"), "Controles de publicación"

    assert_no_difference "Post.count" do
      patch post_review_path(entry), params: { decision: "approved", reason: ["Unexpected reason"] }
    end
    assert_equal "Indica un motivo de entre 1 y 500 caracteres.", flash[:alert]
    assert_nil entry.reload.decision

    BoardSetting.current.update!(read_only: true)
    get post_reviews_path
    assert_select ".queue-summary", "El foro está en modo de solo lectura. Aún puedes rechazar mensajes."
    assert_select "button[name=decision][value=approved]", count: 0
    assert_select "button[name=decision][value=declined]", count: 2
  end

  test "owners see localized activity, plural counts, validation and stale settings" do
    sign_in @owner
    get admin_spam_settings_path
    assert_select ".acp-main h1", "Protección contra el spam"
    assert_select "a[href=?]", post_reviews_path(filter: "flagged"), text: "0 mensajes marcados pendientes de revisión"
    SpamActivity.record!("post_review", "domain")
    hold(@forum, "Oferta", signal: "domain")
    get admin_spam_settings_path
    assert_select "a[href=?]", post_reviews_path(filter: "flagged"), text: "1 mensaje marcado pendiente de revisión"
    assert_select "dt", "Mensaje enviado a revisión · Coincidencia con una regla de dominio"
    assert_equal ["post_review", "domain"], SpamActivity.sole.values_at(:surface, :signal)
    assert_select "label[for=spam_setting_new_chat_limit]", "Mensajes de chat por minuto"
    assert_no_match(/translation_missing|Matched a domain rule|Extra spam protection/, response.body)

    patch admin_spam_settings_path, params: { revision: "new", spam_setting: { email_domains: "*.example",
      phrases: "a", signup_attempts: "texto", new_member_days: "2.5", new_chat_limit: 99 } }
    assert_response :unprocessable_content
    assert_select "[role=alert]", /La lista de dominios de correo admite hasta 50 dominios/
    assert_select "[role=alert]", /La lista de frases admite hasta 50 frases/
    assert_select "[role=alert]", /El límite de intentos de registro debe ser un número/
    assert_select "[role=alert]", /La antigüedad de la cuenta debe ser un número entero/
    assert_select "[role=alert]", /El límite de mensajes de chat debe estar entre 0 y 12/
    patch admin_spam_settings_path, params: { revision: "new", spam_setting: { enabled: "0" } }
    assert_redirected_to admin_spam_settings_path
    assert_equal "Se ha guardado la configuración de protección contra el spam.", flash[:notice]
    patch admin_spam_settings_path, params: { revision: "new", spam_setting: { enabled: "1" } }
    assert_response :conflict
    assert_select ".alert", /Otro administrador ha guardado la configuración/
    assert_select ".acp-main strong", "La protección adicional contra el spam está en pausa."
    assert_not SpamSetting.current.enabled?
  end

  test "every stored activity code keeps its English label and has a Spanish translation" do
    { "signals" => SpamActivity::LABELS, "surfaces" => SpamActivity::SURFACES }.each do |section, mapping|
      mapping.each do |code, label|
        key = "spam_staff.#{section}.#{code}"
        assert_equal label, I18n.t!(key, locale: :en)
        assert_not_equal label, I18n.t!(key, locale: :"es-ES", fallback: false)
      end
    end
  end

  private

  def hold(destination, title, signal: nil, author: @writer)
    input = { body_title: title, body: title, submission_key: SecureRandom.uuid }
    PostReview.hold!(author, destination.is_a?(Forum) ? destination : destination.forum,
      Composition.new(author, destination, input), spam_signal: signal)
  end
end
