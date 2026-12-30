require "test_helper"

class ImportedRanksTest < ActionDispatch::IntegrationTest
  setup do
    @owner = create_member(name: "Host", role: "owner")
    @forum = Category.create!(name: "Club").forums.create!(name: "News")
    ImportReference.create!(source: "river", kind: "forum", original_id: 1, local_id: @forum.id)
    @special = ImportedRank.create!(source: "river", original_id: 1, label: "Founders", stars: 4, image: "{theme}/badge.gif")
    @automatic = ImportedRank.create!(source: "river", original_id: 2, label: "Regulars", minimum_posts: 40)
    @other = ImportedRank.create!(source: "lake", original_id: 1, label: "Other board")
    @path = admin_imported_rank_path("river", @special)
  end

  test "only owners can inspect or adopt ranks even in a forum they moderate" do
    member = create_member
    group = Group.create!(name: "Stewards")
    group.members << member
    @forum.forum_grants.create!(audience: "group", group: group, can_view: true, can_read: true, can_moderate: true)
    get admin_imported_ranks_path("river")
    assert_redirected_to new_session_path
    sign_in member
    get admin_imported_ranks_path("river")
    assert_response :forbidden
    get @path
    assert_response :forbidden
    refute_includes response.body, @special.label
    patch @path, params: { confirm: "1", revision: @special.revision }
    assert_response :forbidden
    assert_empty Rank.all
  end

  test "audit link, metadata, pagination and adoption are scoped to one source" do
    holder = add_holder("Sandy")
    24.times { |n| ImportedRank.create!(source: "river", original_id: n + 3, label: "Badge #{n}") }
    sign_in @owner
    get admin_import_audit_path("river")
    assert_select "a[href=?]", admin_imported_ranks_path("river"), text: "Review imported ranks"
    get admin_imported_ranks_path("river")
    assert_response :success
    assert_select ".rank-row", count: 25
    assert_select "a[href=?]", @path, text: "Founders"
    assert_select ".rank-row", /4 stars/
    assert_select ".rank-row code", "badge.gif"
    assert_select "[src*='badge.gif'], [href*='badge.gif']", count: 0
    assert_select ".rank-row", /1 linked imported member/
    assert_select ".rank-row", /Minimum 40 posts/
    assert_select "input[name=confirm]", count: 0
    refute_match(/Other board|Sandy|Badge 23/, response.body)
    get admin_imported_ranks_path("river", page: 2)
    last = ImportedRank.find_by!(source: "river", original_id: 26)
    assert_select ".rank-row", count: 1
    details = admin_imported_rank_path("river", last, list_page: 2)
    assert_select "a[href=?]", details, text: "Badge 23"
    get details
    assert_select "a[href=?]", admin_imported_ranks_path("river", page: 2, anchor: "imported_rank_#{last.id}")
    assert_select "label", /without assigning it to anyone/
    get admin_imported_ranks_path("missing")
    assert_response :not_found
    get admin_imported_rank_path("river", @other)
    assert_response :not_found
    patch admin_imported_rank_path("river", @other), params: { confirm: "1", revision: @other.revision }
    assert_response :not_found
    assert_empty Rank.all
    assert_nil holder.reload.rank_id
  end

  test "one explicit confirmation covers all pages of linked members and no one else" do
    members = 26.times.map { |i| add_holder("Member%02d" % i) }
    sign_in @owner
    get @path
    assert_response :success
    assert_includes response.headers["Cache-Control"], "no-store"
    assert_select ".rank-row", count: 25
    assert_select ".rank-row strong", "Member00"
    refute_match(/Member25|private-contact/, response.body)
    assert_select "label", /all 26 listed members across all pages/
    assert_select "input[name=confirm][required]:not([checked])"
    revision = css_select("input[name=revision]").sole["value"]
    get @path, params: { page: 2 }
    assert_select ".rank-row strong", count: 1, text: "Member25"
    assert_select "input[name=revision][value=?]", revision
    patch @path, params: { revision: revision }
    assert_response :unprocessable_content
    assert_select "#submission-error[role=alert][autofocus]", /Tick the box/
    assert_empty Rank.all
    assert_difference "Rank.count", 1 do
      patch @path, params: { confirm: "1", revision: revision, page: 2, member_ids: [@owner.id], name: "Forged" }
      assert_redirected_to @path
    end
    active = @special.reload.rank
    assert_equal "Founders", active.name
    assert_equal members.map(&:id).sort, active.members.ids.sort
    assert_empty @special.holders
    assert_equal ["member"], active.members.distinct.pluck(:role)
    assert_equal 26, active.members.restricted.count
    follow_redirect!
    assert_select "a[href=?]", edit_admin_rank_path(active)
    assert_select "h2", "26 current holders"
    assert_select "input[name=confirm]", count: 0
    get admin_imported_ranks_path("river")
    assert_select "a[href=?]", edit_admin_rank_path(active)
    assert_select ".rank-row", /26 current holders/
    patch @path, params: { confirm: "1", revision: revision }
    assert_response :conflict
    assert_select "input[name=confirm]", count: 0
    assert_equal 1, Rank.count
  end

  test "stale membership and existing rank conflicts leave every assignment unchanged" do
    first = add_holder("One")
    sign_in @owner
    get @path
    revision = css_select("input[name=revision]").sole["value"]
    second = add_holder("Two")
    patch @path, params: { revision: revision, confirm: "1" }
    assert_response :conflict
    assert_select "#submission-error[role=alert][autofocus]", /Review this rank again/
    assert_select "input[name=confirm]:not([checked])"
    assert_select ".rank-row", count: 2
    assert_empty Rank.all
    existing = Rank.create!(name: "Historian")
    second.update!(rank: existing)
    patch @path, params: { revision: @special.revision, confirm: "1" }
    assert_response :conflict
    assert_nil first.reload.rank_id
    assert_equal existing, second.reload.rank
    assert_equal 2, @special.holders.count
    assert_equal [existing], Rank.all
  end

  test "ranks outside the board limits remain readable without offering adoption" do
    @special.update!(label: "R" * 33)
    @automatic.update!(minimum_posts: Rank::MAX_POSTS + 1)
    sign_in @owner
    [@special, @automatic].each do |item|
      get admin_imported_rank_path(item.source, item)
      assert_response :success
      assert_select "h2", text: item.label
      assert_select ".notice", /stays in the archive/
      assert_select "input[name=confirm], input[name=revision]", count: 0
    end
  end

  test "Spanish review distinguishes automatic thresholds from special assignments" do
    @owner.update!(locale: "es-ES")
    add_holder("Invitado")
    sign_in @owner
    get admin_imported_ranks_path("river")
    assert_select "h1", "Revisar rangos importados"
    assert_select ".rank-row", /Mínimo 40 mensajes/
    assert_select ".rank-row", /4 estrellas/
    get @path
    assert_select "label", /asignárselo al miembro de la lista/
    assert_select ".translation_missing", count: 0
    path = admin_imported_rank_path("river", @automatic)
    get path
    assert_select "label", /rango automático para todo el foro/
    assert_select "p", /no conceden permisos/
    assert_select ".translation_missing", count: 0
    patch path, params: { confirm: "1", revision: "stale" }
    assert_response :conflict
    assert_select ".acp-menu a[aria-current=page][href=?]", admin_transfer_path, text: /Importar y exportar/
    assert_select ".acp-menu a[href=?]", admin_groups_path, text: /Grupos/
    assert_select "#submission-error[role=alert][autofocus]", /Vuelve a revisar el rango/
    patch path, params: { confirm: "1", revision: @automatic.revision, minimum_posts: "1" }
    assert_redirected_to path
    follow_redirect!
    assert_select "[role=status]", /Se ha adoptado el rango/
    assert_equal 40, @automatic.reload.rank.minimum_posts
    assert_nil @special.reload.rank_id
    assert_empty Member.where.not(rank_id: nil)
  end

  private

  def add_holder(name)
    member = Member.create!(name: name, suspended_at: Time.current)
    ArchiveIdentity.create!(member: member, status: "active", contact: "private-contact@example.test")
    @special.holders.create!(member: member)
    member
  end
end
