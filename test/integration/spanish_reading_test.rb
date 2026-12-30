require "test_helper"

class SpanishReadingTest < ActionDispatch::IntegrationTest
  setup do
    @reader = create_member(name: "ReaderWithALongName12345", locale: "es-ES")
    @writer = create_member(name: "Maple")
    @forum = Category.create!(name: "Club").forums.create!(name: "Planning")
    @topic = @forum.start_topic(@writer, "Board games", "Who is playing?")
    @topic.posts.first.update!(created_at: Time.utc(2026, 12, 18, 19, 30))
    PrivateMessage.deliver!(@writer, @reader.id, body: "A private message", key: SecureRandom.hex(16))
    sign_in(@reader)
  end

  test "Spanish locale displays translated member journeys in both themes" do
    %w[classic midnight].each do |theme|
      patch profile_path, params: { member: { theme: theme, time_zone: "Madrid" } }
      assert_redirected_to member_path(@reader)
      {
        root_path => "Índice de foros", members_path => "Buscar un miembro",
        edit_profile_path => "Editar perfil", forum_path(@forum) => "Seguir este foro",
        topic_path(@topic) => "Respuesta rápida", new_posts_path => "Temas sin leer",
        search_path => "Buscar en los foros", conversations_path => "Mensajes privados",
        conversation_path(@writer) => "Archivar conversación", subscriptions_path => "Suscripciones",
        alerts_path => "Avisos", bookmarks_path => "Marcadores", drafts_path => "Borradores",
        my_submissions_path => "Mis envíos", personal_export_path => "Descargar tus datos",
        faq_path => "Preguntas frecuentes", account_closure_path => "Cerrar tu cuenta",
        password_recovery_codes_path => "Códigos de recuperación de contraseña"
      }.each do |url, translated|
        get url
        assert_response :success
        assert_select "html[lang=es-ES][data-theme=#{theme}]"
        assert_includes response.body, translated
        assert_select ".translation_missing", count: 0
      end
      get topic_path(@topic)
      assert_select ".posthead time", text: "18 dic 2026 a las 20:30"
      assert_select "a[aria-label=?]", "Enlace permanente al mensaje 1"
      assert_includes response.body, "Who is playing?"
      assert_select "label[for=body]", text: "Mensaje"
    end
    get edit_profile_path
    assert_select "option[value=es-ES][selected]"
    assert_select "label[for=member_locale]", text: "Idioma y formato de fecha"
    guest = open_session
    guest.get topic_path(@topic)
    guest.assert_select "html[lang=en][data-theme=classic]"
  end
end
