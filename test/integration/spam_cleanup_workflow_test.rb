require "test_helper"

class SpamCleanupWorkflowTest < ActionDispatch::IntegrationTest
  setup do
    @moderator = create_member(name: "Maple", locale: "es-ES")
    @author = create_member(name: "River")
    @group = Group.create!(name: "Stewards")
    @group.members << @moderator
    @forum = Category.create!(name: "Club").forums.create!(name: "Market", access_mode: "public")
    @grant = grant(@forum)
    @topic = @forum.start_topic(@author, "Trades", "First post")
    @first = @topic.posts.first
    @first.update!(subject: "Re: <b>Old books</b> & maps")
    @second = @topic.posts.create!(member: @author, body: "Second post", subject: @topic.title)
    @hidden = @forum.category.forums.create!(name: "Staff", access_mode: "staff")
    @hidden_post = @hidden.start_topic(@author, "Staff discussion", "Private body").posts.first
    @hidden_post.update!(subject: "Private subject")
    sign_in @moderator
  end

  test "Spanish cleanup keeps the member page through review, validation, receipt and restore" do
    list = second_page
    assert_select "h1", "Limpieza de spam"
    assert_select ".cleanup-post", count: 2
    assert_select ".post-subject", count: 1, text: @first.subject
    assert_select ".post-subject b", count: 0
    refute_includes response.body, @hidden_post.subject
    post spam_cleanup_selection_path, params: list.merge(ids: [@first.id, @second.id])
    assert_response :success
    assert_select "h1", "¿Eliminar 2 mensajes?"
    assert_select "a[href=?]", @page_two, count: 2
    assert_select "a[href=?]", @page_two, text: "Cancelar"
    assert_select ".post-subject", count: 1, text: @first.subject
    assert_select ".post-subject b, .translation_missing", count: 0
    refute_includes response.body, @hidden_post.subject

    post spam_cleanup_path, params: form_values("token").merge(reason: " ")
    assert_response :unprocessable_content
    assert_select "#submission-error[role=alert][autofocus]", /Motivo/
    assert_select "a[href=?]", @page_two, count: 2
    assert_select ".post-subject", count: 1
    post spam_cleanup_path, params: form_values("token").merge(reason: "Anuncios repetidos")
    batch = SpamCleanupBatch.sole
    receipt = spam_cleanup_batch_path(batch, posts_page: 2)
    assert_redirected_to receipt
    follow_redirect!
    assert_select "h1", "Lote de limpieza n.º #{batch.id}"
    assert_select "a[href=?]", @page_two, text: "Volver a los mensajes del miembro"
    assert_select "input[value='Restaurar 2 mensajes']"
    assert_select ".translation_missing, .post-subject", count: 0
    refute_includes response.body, "Old books"
    undo = css_select("form.editor").sole["action"]
    get @page_two
    assert_select ".cleanup-post", count: SpamCleanup::MAX
    assert_select "#spam-selection input[name=page]", count: 0
    patch undo, params: { reason: "Error de selección" }
    assert_redirected_to receipt
    follow_redirect!
    assert_select "[role=status]", "Se ha restaurado el lote."
    assert_select "a[href=?]", @page_two
    assert_select "input[value='Restaurar 2 mensajes']", count: 0
    get @page_two
    assert_select ".cleanup-post", count: 2
    assert_select ".post-subject", text: @first.subject
  end

  test "an empty spam selection explains how to continue and keeps the member page" do
    list = second_page
    assert_no_difference "Post.count" do
      post spam_cleanup_selection_path, params: list
    end
    assert_redirected_to @page_two
    follow_redirect!
    assert_select "[role=status]", "Selecciona al menos un mensaje para revisarlo."
    assert_select ".cleanup-post", count: 2
  end

  test "a changed subject invalidates both lists and decisions and returns to a fresh scoped list" do
    list = second_page
    post spam_cleanup_selection_path, params: list.merge(ids: [@first.id])
    assert_select "h1", "¿Eliminar 1 mensaje?"
    decision = form_values("token")
    @first.update_column(:subject, "Revised subject")
    assert_no_difference %w[SpamCleanupBatch.count ModerationEvent.count Post.count] do
      post spam_cleanup_selection_path, params: list.merge(ids: [@first.id])
      assert_redirected_to @page_two
      assert_match(/selección ha cambiado/, flash[:alert])
      post spam_cleanup_path, params: decision.merge(reason: "Mensaje repetido")
      assert_redirected_to @page_two
      follow_redirect!
      assert_select ".post-subject", text: "Revised subject"
      assert_select ".cleanup-post", count: 2
    end
  end

  test "return parameters never choose a target or reveal a subject after permission changes" do
    list = second_page
    post spam_cleanup_selection_path, params: list.merge(ids: [@first.id], member_id: @moderator.id)
    assert_select "a[href=?]", @page_two, count: 2
    decision = form_values("token")
    grant(@forum.category.forums.create!(name: "Elsewhere", access_mode: "public"))
    @grant.destroy!
    assert_no_difference %w[SpamCleanupBatch.count ModerationEvent.count Post.count] do
      post spam_cleanup_path, params: decision.merge(reason: "Spam")
      assert_redirected_to @page_two
      follow_redirect!
      assert_select ".cleanup-post, .post-subject", count: 0
      refute_includes response.body, "Old books"
      refute_includes response.body, @hidden_post.subject
      post spam_cleanup_selection_path, params: list.merge(ids: [@hidden_post.id], page: [2], member_id: [@author.id],
        return_to: "https://example.invalid/")
      assert_redirected_to spam_cleanup_path
    end
  end

  test "individual cleanup review verifies the event and keeps the receipt through cancel and restoration" do
    cleanup = lambda do |entry|
      selected = SpamCleanup.select(@moderator, [entry.id.to_s], SpamCleanup.list_token(@moderator, [entry]))
      SpamCleanup.commit!(@moderator, selected.token, "Spam")
    end
    receipt = cleanup.call(@first)
    unrelated = cleanup.call(@second)
    origin = spam_cleanup_batch_path(receipt, posts_page: 2)
    review = edit_post_removal_path(@first, receipt_id: receipt.id, posts_page: 2)
    get origin
    assert_select "a[href=?]", review
    get edit_post_removal_path(@first, receipt_id: unrelated.id)
    assert_response :not_found
    get edit_post_removal_path(@first, receipt_id: receipt.id, report_id: 7)
    assert_response :not_found
    get review
    assert_response :success
    assert_select ".post-subject", text: @first.subject
    assert_select ".post-subject b", count: 0
    assert_select "a[href=?]", origin, text: "Cancelar"
    action = css_select(".removal-review form").sole["action"]
    revision = css_select("input[name=revision]").sole["value"]
    patch action, params: { revision: revision, reason: "" }
    assert_response :unprocessable_content
    assert_select "a[href=?]", origin
    patch post_removal_path(@first, receipt_id: unrelated.id), params: { revision: revision, reason: "Error" }
    assert_response :not_found
    Post.removed.find(@first.id).update_column(:subject, "Actualizado")
    patch action, params: { revision: revision, reason: "Error" }
    assert_response :conflict
    assert_select ".post-subject", text: "Actualizado"
    assert_select "a[href=?]", origin
    patch action, params: { revision: css_select("input[name=revision]").sole["value"], reason: "Error" }
    assert_redirected_to origin
    assert_equal "Actualizado", Post.find(@first.id).subject
    cleanup.call(@first.reload)
    get review
    assert_response :not_found
  end

  test "receipt pagination survives restoration and stale decisions" do
    batches = 26.times.map do |i|
      post = @topic.posts.create!(member: @author, body: "Offer #{i}")
      selection = SpamCleanup.select(@moderator, [post.id.to_s], SpamCleanup.list_token(@moderator, [post]))
      SpamCleanup.commit!(@moderator, selection.token, "Spam")
    end
    batch = batches.first
    index = spam_cleanup_batches_path(page: 2)
    receipt = spam_cleanup_batch_path(batch, page: 2)
    get index
    assert_select "h1", "Historial de limpieza de spam"
    assert_select "a[href=?]", receipt, text: "Lote n.º #{batch.id}"
    assert_select "form.page-jump[action=?]", spam_cleanup_batches_path
    get receipt
    assert_select "a[href=?]", index, text: "Todos los justificantes"
    assert_select "input[value='Restaurar 1 mensaje']"
    undo = css_select("form.editor").sole["action"]
    patch undo, params: { reason: "" }
    assert_redirected_to receipt
    assert_match(/Motivo/, flash[:alert])
    patch undo, params: { reason: "Error" }
    assert_redirected_to receipt
    patch undo, params: { reason: "Repetición" }
    assert_redirected_to receipt
    follow_redirect!
    assert_select "[role=status]", /El lote ha cambiado/
    assert_select "a[href=?]", index
    assert_select ".translation_missing", count: 0
  end

  private

  def grant(forum)
    forum.forum_grants.create!(group: @group, audience: "group", can_view: true, can_read: true, can_moderate: true)
  end

  def second_page
    SpamCleanup::MAX.times { |i| @topic.posts.create!(member: @author, body: "Later #{i}") }
    @page_two = spam_cleanup_path(member_id: @author.id, page: 2)
    get @page_two
    assert_response :success
    form_values("list_token")
  end

  def form_values(token)
    form = token == "list_token" ? "#spam-selection" : "form.editor"
    [token, "member_id", "page"].to_h do |name|
      [name.to_sym, css_select("#{form} input[name=#{name}]").sole["value"]]
    end
  end
end
