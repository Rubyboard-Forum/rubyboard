require "test_helper"

class MemberFormsLocaleTest < ActionDispatch::IntegrationTest
  setup do
    @owner = create_member(name: "Host", role: "owner", locale: "es-ES")
    @reader = create_member(name: "Reader", locale: "es-ES")
    @forum = Category.create!(name: "Club").forums.create!(name: "Routes", access_mode: "public")
    @topic = @forum.start_topic(@reader, "Walk", "Meet at nine.")
  end

  test "topic settings and print use Spanish while keeping submitted values" do
    sign_in @owner
    get edit_topic_path(@topic)
    assert_response :success
    assert_select "h1", text: "Ajustes del tema"
    assert_select "option[value=forum]", text: "Fijar en este foro"
    assert_select "option[value=board]", text: "Anunciar en todos los foros"
    patch topic_path(@topic), params: { title: "Walk", pin_scope: "forum", reason: "" }
    assert_response :unprocessable_content
    assert_select "[role=alert]", /Indica un motivo/
    patch topic_path(@topic), params: { title: "Walk", pin_scope: "forum", reason: "Organizar" }
    assert_redirected_to topic_path(@topic)
    follow_redirect!
    assert_select ".notice", /Se han guardado los ajustes del tema/
    get print_topic_path(@topic)
    assert_select ".print-actions a", text: "Volver al tema"
    assert_select ".print-title p", /1 mensaje/
  end

  test "forum and subforum forms and notices use Spanish" do
    sign_in @owner
    get edit_forum_path(@forum)
    assert_select "h1", text: "Editar foro"
    assert_select "label[for=forum_location]", text: "Categoría y foro principal"
    assert_select "#forum_location option[selected]", text: "Nivel principal de #{@forum.category.name}"
    assert_select "#forum-location-help", /Se moverán también sus subforos/
    get new_forum_subforum_path(@forum)
    assert_select "h1", text: "Añadir un subforo a Routes"
    assert_select "option[value=groups]", text: "Grupos seleccionados"
    post forum_subforums_path(@forum), params: { forum: { name: "Child", access_mode: "inherit" } }
    follow_redirect!
    assert_select ".notice", /Se ha creado el subforo/
    post mark_read_forum_path(@forum)
    follow_redirect!
    assert_select ".notice", /Se ha marcado Routes como leído/
  end

  test "saved searches and photo controls use Spanish" do
    sign_in @reader
    get topic_path(@topic)
    assert_select ".post-photo-add summary", text: "Añadir una foto"
    assert_select ".post-photo-add small", /Hasta cuatro fotos/
    post saved_searches_path, params: { saved_search: { name: "Walks", q: "Walk" } }
    assert_redirected_to saved_search_path(SavedSearch.sole)
    follow_redirect!
    assert_select ".notice", /Se ha guardado la búsqueda/
    delete saved_search_path(SavedSearch.sole)
    follow_redirect!
    assert_select ".notice", /Se ha eliminado la búsqueda guardada/
    assert_select ".pad strong", text: "Guardar esta búsqueda"
    get new_forum_topic_path(@forum)
    assert_select ".format-help", /hola/
    assert_select 'button[data-smiley=":)"][aria-label="Sonrisa"]', 1
  end
end
