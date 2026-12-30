require "test_helper"

class ModerationCaseContextTest < ActionDispatch::IntegrationTest
  setup do
    @reporter = create_member(name: "Reporter")
    @author = create_member(name: "Writer")
    @moderator = create_member(name: "Steward")
    @peer = create_member(name: "Guide")
    @forum = Category.create!(name: "Club").forums.create!(name: "Review", access_mode: "public")
    group = Group.create!(name: "Moderation team")
    group.members << [@moderator, @peer]
    @grant = @forum.forum_grants.create!(audience: "group", group: group, can_view: true, can_read: true, can_moderate: true)
    @topic = @forum.start_topic(@author, "Review topic", "Original public post")
    @post = @topic.posts.sole
    @report = Report.submit!(@reporter, @post.id, category: "spam", details: "Private concern", revision: 0)
  end

  test "the last report on the second sorted page remembers its queue through every case action and conflict" do
    25.times do |index|
      entry = @topic.posts.create!(member: @author, body: "Earlier report #{index}")
      Report.create!(post_id: entry.id, reporter: @reporter, author: @author, forum: @forum, category: "spam", created_at: 1.day.ago - index.seconds)
    end
    sign_in @moderator
    filters = { sort: "oldest", page: 2 }
    queue = moderation_reports_path(**filters)
    target = moderation_report_path(@report, **filters)
    get queue
    assert_response :success
    assert_select ".panel .row a[href=?]", target, count: 1
    get target
    assert_select "a[href=?]", queue, text: "Moderation queue"
    assert_select "form[action=?]", claim_moderation_report_path(@report, **filters)
    patch claim_moderation_report_path(@report, **filters)
    assert_redirected_to target
    follow_redirect!
    assert_select "form[action=?]", note_moderation_report_path(@report, **filters)
    assert_select "form[action=?]", release_moderation_report_path(@report, **filters)
    assert_select "form[action=?]", resolve_moderation_report_path(@report, **filters)
    assert_no_difference "ReportEvent.count" do
      post note_moderation_report_path(@report, **filters), params: { staff_note: " " }
      assert_redirected_to target
    end
    post note_moderation_report_path(@report, **filters), params: { staff_note: "Private case note" }
    assert_redirected_to target
    patch release_moderation_report_path(@report, **filters)
    assert_redirected_to target
    assert_no_difference "ReportEvent.count" do
      patch resolve_moderation_report_path(@report, **filters), params: { disposition: "dismissed", resolution_reason: "Reviewed" }
      assert_redirected_to target
    end
    patch claim_moderation_report_path(@report, **filters)
    assert_redirected_to target
    patch resolve_moderation_report_path(@report, **filters), params: { disposition: "dismissed", resolution_reason: "Reviewed" }
    assert_redirected_to target
    follow_redirect!
    assert_select "a[href=?]", queue, text: "Moderation queue"
    get queue
    assert_response :success
    # Closing the last case may shrink the queue. Pagination must clamp it.
    assert_select ".panel .row", count: 25
    assert_select "[aria-label='Sort cases'] a[aria-current='true']", "Oldest first"
  end

  test "reviewing an appeal retains the actionable queue and sanitizes invalid case context" do
    @report.claim!(@peer)
    @report.resolve!(@peer, disposition: "warning", reason: "Observe the rules.")
    @report.appeal_warning!(@author, "Please review")
    sign_in @moderator
    filters = { queue: "actionable", sort: "oldest", page: 2 }
    target = moderation_report_path(@report, **filters)
    get target
    assert_select "a[href=?]", moderation_reports_path(**filters), text: "Moderation queue"
    patch claim_moderation_report_path(@report, **filters)
    assert_redirected_to target
    follow_redirect!
    assert_select "form[action=?]", review_moderation_report_path(@report, **filters)
    patch review_moderation_report_path(@report, **filters), params: { outcome: "overturned", review_reason: "Reviewed again" }
    assert_redirected_to target
    assert_equal "overturned", @report.reload.appeal.outcome
    get moderation_report_path(@report, queue: "closed", sort: "oldest", page: "javascript:alert(1)", return_to: "https://example.invalid")
    assert_select "a[href=?]", moderation_reports_path(queue: "closed"), text: "Moderation queue"
    assert_select "a[href^='https://example.invalid']", count: 0
  end

  test "case-launched deletion and restoration return to the authorized report, including stale forms" do
    sign_in @moderator
    filters = { queue: "appeals", page: 2 }
    target = moderation_report_path(@report, **filters)
    context = filters.merge(report_id: @report.id)
    get target
    assert_select "a[href=?]", new_post_removal_path(@post, **context), text: "Delete post"
    get new_post_removal_path(@post, **context)
    assert_select "a[href=?]", target, text: "Cancel"
    assert_select "form[action=?]", post_removal_path(@post, **context)
    post post_removal_path(@post, **context), params: { reason: "", revision: PostRemoval.revision(@post) }
    assert_response :unprocessable_content
    assert_select "form[action=?]", post_removal_path(@post, **context)
    post post_removal_path(@post, **context), params: { reason: "Removed for review", revision: PostRemoval.revision(@post) }
    assert_redirected_to target
    follow_redirect!
    assert_select "a[href=?]", edit_post_removal_path(@post, **context), text: "Restore post"
    get edit_post_removal_path(@post, **context)
    assert_select "a[href=?]", target, text: "Cancel"
    assert_select "form[action=?]", post_removal_path(@post, **context)
    patch post_removal_path(@post, **context), params: { reason: "Restored after review", revision: PostRemoval.revision(Post.with_removed.find(@post.id)) }
    assert_redirected_to target
    assert Post.exists?(@post.id)
    # A report about another post cannot be used as a return destination,
    # even when the moderator could legitimately review both cases.
    unrelated = @topic.posts.create!(member: @author, body: "Other post")
    assert_no_difference "ModerationEvent.count" do
      get new_post_removal_path(unrelated, **context)
      assert_response :not_found
      post post_removal_path(unrelated, **context), params: { reason: "Forged association", revision: PostRemoval.revision(unrelated) }
      assert_response :not_found
    end
    assert Post.exists?(unrelated.id)
    @grant.destroy!
    get new_post_removal_path(@post, **context)
    assert_response :not_found
  end

  test "Spanish case details, resolution notices, appeal and restoration controls are translated" do
    @moderator.update!(locale: "es-ES")
    @peer.update!(locale: "es-ES")
    @author.update!(locale: "es-ES")
    sign_in @moderator
    get moderation_report_path(@report)
    assert_response :success
    assert_select "h1", "Denuncia n.º #{@report.id}"
    assert_includes response.body, "Denunciado por"
    assert_includes response.body, "La copia caduca el"
    assert_select "button", text: "Asumir denuncia"
    assert_select "a[href='#report-decision']", count: 0
    patch claim_moderation_report_path(@report)
    follow_redirect!
    assert_includes response.body, "Caso asignado."
    assert_select "h2", "Resolver denuncia"
    assert_select "a[href='#report-decision']", "Resolver denuncia"
    assert_select "#report-decision form[action=?]", resolve_moderation_report_path(@report)
    assert_select "option[value='warning']", "Emitir una advertencia"
    post note_moderation_report_path(@report), params: { staff_note: "Nota confidencial" }
    follow_redirect!
    assert_includes response.body, "Nota de moderación añadida."
    patch resolve_moderation_report_path(@report), params: { disposition: "warning", resolution_reason: "Revisa las reglas." }
    follow_redirect!
    assert_includes response.body, "Denuncia cerrada."
    assert_includes response.body, "Advertencia emitida"
    assert_select "h2", "Historial de moderación"
    context = { report_id: @report.id }
    get new_post_removal_path(@post, **context)
    assert_select "h1", "Eliminar publicación"
    post post_removal_path(@post, **context), params: { reason: "Revisión", revision: PostRemoval.revision(@post) }
    assert_redirected_to moderation_report_path(@report)
    follow_redirect!
    assert_includes response.body, "Publicación eliminada."
    get edit_post_removal_path(@post, **context)
    assert_select "h1", "Restaurar publicación"
    assert_includes response.body, "La publicación original volverá"
    patch post_removal_path(@post, **context), params: { reason: "Verificada", revision: PostRemoval.revision(Post.with_removed.find(@post.id)) }
    follow_redirect!
    assert_includes response.body, "Publicación restaurada."
    @report.reload.appeal_warning!(@author, "Solicito revisión")
    delete session_path
    sign_in @peer
    patch claim_moderation_report_path(@report)
    follow_redirect!
    assert_select "h2", "Revisar apelación"
    assert_select "a[href='#report-decision']", "Revisar apelación"
    assert_select "#report-decision form[action=?]", review_moderation_report_path(@report)
    assert_select "option[value='overturned']", "Retirar advertencia"
    patch review_moderation_report_path(@report), params: { outcome: "overturned", review_reason: "Verificación completa" }
    follow_redirect!
    assert_includes response.body, "Apelación resuelta."
    assert_includes response.body, "Advertencia retirada"
    delete session_path
    sign_in @author
    get reports_path
    assert_includes response.body, "Advertencia retirada"
    assert_not_includes response.body, "Nota confidencial"
  end
end
