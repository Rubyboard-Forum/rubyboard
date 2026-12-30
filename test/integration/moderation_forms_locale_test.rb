require "test_helper"

class ModerationFormsLocaleTest < ActionDispatch::IntegrationTest
  setup do
    @owner = create_member(name: "Host", role: "owner", locale: "es-ES")
    @writer = create_member(name: "Writer")
    @forum = Category.create!(name: "Club").forums.create!(name: "Garden")
    @other = @forum.category.forums.create!(name: "Other")
    @topic = @forum.start_topic(@writer, "Plants", "Hello")
    @post = @topic.posts.sole
    @reply = @topic.posts.create!(member: @writer, body: "Second")
    sign_in(@owner)
  end

  test "posting bans and warnings retain actions and translate feedback" do
    get new_post_forum_ban_path(@post)
    assert_response :success
    assert_select "html[lang=es-ES]"
    assert_select "form[action=?]", post_forum_ban_path(@post)
    assert_select "select[name=duration] option[value=ban]", text: "Prohibición permanente"
    assert_select "input[type=submit][value='Prohibir publicar']"
    post post_forum_ban_path(@post), params: { revision: ForumBan.revision(@post), duration: "ban", reason: "Private" }
    assert_response :unprocessable_content
    assert_includes response.body, "Escribe el nombre exacto del miembro para una prohibición permanente."
    post post_forum_ban_path(@post), params: { revision: ForumBan.revision(@post), duration: "15", reason: "Private" }
    assert_redirected_to post_path(@post)
    follow_redirect! while response.redirect?
    assert_includes response.body, "Se ha prohibido publicar en Garden."
    ban = ForumBan.sole
    get forum_bans_path
    assert_select "h1", text: "Prohibiciones de publicar"
    assert_select "a[aria-label='Revisar la prohibición de Writer en Garden'][href=?]", edit_forum_ban_path(ban)
    get edit_forum_ban_path(ban)
    assert_select "input[type=submit][value='Levantar la prohibición de publicar']"
    patch forum_ban_path(ban), params: { revision: ban.moderation_event_id, reason: "Resolved" }
    follow_redirect! while response.redirect?
    assert_includes response.body, "Se ha levantado la prohibición de publicar."

    get new_post_warning_path(@post)
    assert_select "select[name=category] option[value=harassment]", text: "Acoso"
    post post_warning_path(@post), params: { revision: PostWarning.revision(@post), category: "other", reason: "Please be kind" }
    follow_redirect! while response.redirect?
    assert_includes response.body, "Advertencia enviada."
    get new_post_warning_path(@post)
    assert_includes response.body, "Ya se ha enviado una advertencia por esta publicación."
  end

  test "staff editing and account restrictions use Spanish and keep protections" do
    get edit_staff_post_path(@post)
    assert_select "h1", text: "Editar la publicación de un miembro"
    assert_select "form[action=?] input[name=reason][required]", staff_post_path(@post)
    assert_select "input[type=submit][value='Guardar edición del personal']"
    get admin_sanctions_path
    assert_select "h1", text: "Restricciones de cuenta"
    get admin_sanction_path(@writer)
    assert_select "select[name=duration] option[value='60']", text: "1 hora"
    post apply_admin_sanction_path(@writer), params: { revision: Sanction.revision(@writer), duration: "ban", reason: "Private" }
    assert_response :unprocessable_content
    assert_includes response.body, "Escribe el nombre exacto del miembro para confirmar la prohibición."
    post apply_admin_sanction_path(@writer), params: { revision: Sanction.revision(@writer), duration: "15", reason: "Private" }
    follow_redirect! while response.redirect?
    assert_includes response.body, "Suspendida. Cuenta actualizada."
    assert_select "input[type=submit][value='Levantar restricción']"
  end

  test "discussion forms and validation retain operation and destination values" do
    @forum.start_topic(@writer, "Other plants", "Hello again")
    get new_topic_transfer_path(@topic)
    assert_select "h2", text: "Mover a otro foro"
    assert_select "select[name=forum_id] option[value=?]", @other.id.to_s, text: "Other"
    assert_select "input[type=submit][value='Fusionar temas']"
    revision = TopicTransfer.revision(@topic)
    post topic_transfer_path(@topic), params: { operation: "move", forum_id: @other.id, revision: revision, reason: "Reason" }
    assert_response :unprocessable_content
    assert_includes response.body, "Confirma el cambio de audiencia."
    assert_equal @forum, @topic.reload.forum
    get new_topic_transfer_path(@topic, post_id: @reply.id)
    assert_select "h2", text: "Dividir discusión"
    assert_select "input[type=submit][value='Dividir discusión']"
    assert_select "input[name=post_id][value=?]", @reply.id.to_s
  end
end
