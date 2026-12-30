require "test_helper"

class AdminRankHolderSearchTest < ActionDispatch::IntegrationTest
  setup do
    @owner = create_member(name: "Organiser", role: "owner")
    @rank = Rank.create!(name: "Founding member")
    @other = Rank.create!(name: "Historian")
  end

  test "literal holder name search stays scoped to this rank and includes inactive holders" do
    holder = add_holder("River_side")
    holder.update!(suspended_at: Time.current)
    add_holder("Riverside")
    add_holder("Other")
    outsider = create_member(name: "Another_side", rank: @other)
    sign_in(@owner)

    get edit_admin_rank_path(@rank, q: " _SiDe ")
    assert_response :success
    assert_select "h2.bar", text: "Special rank holders (3)"
    assert_select "#rank-filter[value=?]", "_SiDe"
    assert_select ".rank-row", count: 1 do
      assert_select "strong a", "River_side"
      assert_select "button[aria-label=?]", "Remove rank from River_side"
    end
    assert_select ".rank-row strong a", text: outsider.name, count: 0
    assert_includes response.body, "1 match"
    assert_select "a[href=?]", edit_admin_rank_path(@rank), text: "Clear search"
    get edit_admin_rank_path(@rank, q: "%")
    assert_select ".rank-row", count: 0
    assert_includes response.body, "No holders of this rank match that name."
    get edit_admin_rank_path(@rank, q: holder.email)
    assert_select ".rank-row", count: 0
    get edit_admin_rank_path(@rank, q: ["River_side"])
    assert_response :success
    assert_select ".rank-row", count: 3
  end

  test "holder list is ordered and bounded before loading members and paging preserves only the filter" do
    populate
    sign_in(@owner)
    queries = []
    listener = ->(*args) do
      sql = args.last[:sql]
      queries << sql if sql.include?("ORDER BY LOWER(members.name) ASC") && sql.include?("rank_id")
    end
    ActiveSupport::Notifications.subscribed(listener, "sql.active_record") do
      get edit_admin_rank_path(@rank, q: "CrEw", irrelevant: "discard")
    end
    assert_response :success
    assert_equal 1, queries.size
    assert_match(/LIMIT/i, queries.first)
    assert_select "h2.bar", text: "Special rank holders (22)"
    assert_includes response.body, "21 matches"
    assert_equal (1..20).map { |n| crew_name(n) }, css_select(".rank-row strong a").map(&:text)
    assert_select ".rank-remove", count: 20
    assert_select ".pages a[rel=next][href=?]", edit_admin_rank_path(@rank, q: "CrEw", page: 2)
    assert_select ".page-jump input[type=hidden][name=q][value=?]", "CrEw"
    assert_select ".page-jump input[name=irrelevant]", count: 0
    assert_select "a[href='#rank-settings']"
    assert_select "form[role=search] #rank-filter"
    assert_select "form[role=search] input[name=page]", count: 0

    get edit_admin_rank_path(@rank, q: "CrEw", page: 900)
    assert_response :success
    assert_select ".pages strong[aria-current=page]", text: "2"
    assert_select ".rank-row strong a", text: crew_name(21), count: 1
    assert_select ".rank-remove", count: 1
    assert_select "form[action=?]", remove_admin_rank_path(@rank, @last, q: "CrEw", page: 2)
    assert_select "form[action=?]", assign_admin_rank_path(@rank, q: "CrEw", page: 2)
    assert_select "#rank-settings form[action=?]", admin_rank_path(@rank, q: "CrEw", page: 2)
  end

  test "assigning and removing holders and rank changes preserve the list and clamp an empty last page" do
    populate
    sign_in(@owner)
    filter = { q: "crew", page: 2 }
    back = edit_admin_rank_path(@rank, filter)
    person = create_member(name: "Fresh")
    post assign_admin_rank_path(@rank, filter), params: { member_name: person.name }
    assert_redirected_to back
    assert_equal @rank, person.reload.rank
    assert_equal "member", person.role
    post assign_admin_rank_path(@rank, filter), params: { member_name: "Missing" }
    assert_redirected_to back
    assert flash[:alert]
    post assign_admin_rank_path(@rank, filter), params: { member_name: person.name }
    assert_response :conflict
    assert_includes response.body, "Fresh already holds this rank."
    assert_select "#rank-filter[value=crew]"
    assert_select ".pages strong[aria-current=page]", text: "2"
    assert_select "form[action=?]", assign_admin_rank_path(@rank, filter)
    elsewhere = create_member(name: "HistorianOne", rank: @other)
    post assign_admin_rank_path(@rank, filter), params: { member_name: elsewhere.name }
    assert_response :conflict
    assert_equal @other, elsewhere.reload.rank
    assert_select "[role=alert] a[href=?]", edit_admin_rank_path(@other)
    assert_select ".pages strong[aria-current=page]", text: "2"
    patch admin_rank_path(@rank, filter), params: { rank: { minimum_posts: "5" } }
    assert_response :unprocessable_content
    assert @rank.reload.special?
    assert_select "#rank-filter[value=crew]"
    assert_select ".pages strong[aria-current=page]", text: "2"
    assert_select "#rank-settings form[action=?]", admin_rank_path(@rank, filter)
    patch admin_rank_path(@rank, filter), params: { rank: { name: "Renamed title" } }
    assert_redirected_to back
    assert_equal "Renamed title", @rank.reload.name
    delete admin_rank_path(@rank, filter), params: { confirm_name: "wrong" }
    assert_redirected_to back
    delete remove_admin_rank_path(@other, @last, filter)
    assert_response :not_found
    assert_equal @rank, @last.reload.rank
    delete remove_admin_rank_path(@rank, @last, filter)
    assert_redirected_to edit_admin_rank_path(@rank, q: "crew")
    assert_nil @last.reload.rank_id
    follow_redirect!
    assert_select ".rank-row", count: 20
    assert_select ".pages", count: 0
    assert_select "h2.bar", text: "Special rank holders (22)"
    assert_includes response.body, "20 matches"
  end

  test "Spanish owners see localized search controls, holder counts and removal feedback" do
    @owner.update!(locale: "es-ES")
    sign_in(@owner)
    get edit_admin_rank_path(@rank)
    assert_includes response.body, "Ningún miembro tiene este rango todavía."
    person = add_holder("Luna")
    get edit_admin_rank_path(@rank, q: "una")
    assert_select "h2.bar", text: "Miembros con este rango especial (1)"
    assert_select "label[for=rank-filter]", text: "Buscar un miembro con este rango"
    assert_select ".rank-remove[aria-label=?]", "Quitar el rango a Luna"
    assert_includes response.body, "1 coincidencia"
    delete remove_admin_rank_path(@rank, person, q: "una")
    assert_equal "Luna vuelve a utilizar los rangos automáticos.", flash[:notice]
    follow_redirect!
    assert_includes response.body, "Ningún miembro con este rango coincide con ese nombre."
    assert_select "a[href=?]", edit_admin_rank_path(@rank), text: "Borrar búsqueda"
    assert_select "h2.bar", text: "Miembros con este rango especial (0)"
  end

  test "Spanish owners can create, edit and delete ranks with translated forms and notices" do
    @owner.update!(locale: "es-ES")
    sign_in(@owner)
    get admin_ranks_path
    assert_select "h1", "Rangos"
    assert_select "h2.bar", "Rangos automáticos"
    assert_select "h2.bar", "Rangos especiales"
    assert_select "label[for=rank_name]", "Nombre del rango"
    assert_select "label[for=rank_minimum_posts]", "Mínimo de mensajes"
    assert_select "input[type=submit][value=?]", "Crear rango"
    assert_select "a[aria-label=?]", "Gestionar Founding member"
    post admin_ranks_path, params: { rank: { name: "Otro", minimum_posts: "3.5" } }
    assert_response :unprocessable_content
    assert_select "[role=alert]", "Mínimo de mensajes debe ser un número entero o estar en blanco"
    post admin_ranks_path, params: { rank: { name: "<Otro>" } }
    assert_response :unprocessable_content
    assert_select "[role=alert]", "Nombre del rango debe ser texto sin formato"
    post admin_ranks_path, params: { rank: { name: "Otro", minimum_posts: "1000001" } }
    assert_response :unprocessable_content
    assert_select "[role=alert]", "Mínimo de mensajes debe estar entre 0 y 1000000"
    post admin_ranks_path, params: { rank: { name: "Otro" } }
    rank = Rank.find_by!(name: "Otro")
    assert_equal "Se ha creado el rango.", flash[:notice]
    follow_redirect!
    assert_select "label[for=member_name]", "Nombre de usuario"
    assert_select "input[type=submit][value=?]", "Guardar rango"
    assert_select "summary.bar", "Eliminar rango"
    assert_select "label[for=confirm_name]", "Escribe Otro para confirmar"
    assert_select "input[type=submit][value=?]", "Eliminar rango"
    patch admin_rank_path(rank), params: { rank: { name: "Otro nuevo" } }
    assert_equal "Se ha guardado el rango.", flash[:notice]
    create_member(name: "Holder", rank: rank)
    patch admin_rank_path(rank), params: { rank: { minimum_posts: "5" } }
    assert_response :unprocessable_content
    assert_select "[role=alert]", "Quita el rango a todos los miembros que lo tienen antes de convertirlo en un rango automático."
    delete admin_rank_path(rank), params: { confirm_name: "Otro" }
    assert_equal "Escribe el nombre exacto del rango para eliminarlo.", flash[:alert]
    delete admin_rank_path(rank), params: { confirm_name: "Otro nuevo" }
    assert_redirected_to admin_ranks_path
    assert_equal "Se ha eliminado el rango. Las cuentas de los miembros se conservan.", flash[:notice]
  end

  test "automatic ranks and ordinary members do not expose the holder listing" do
    holder = add_holder("PrivateHolder")
    automatic = Rank.create!(name: "Regular", minimum_posts: 1)
    ordinary = create_member(name: "Reader")
    sign_in(ordinary)
    get edit_admin_rank_path(@rank, q: "Private", page: 2)
    assert_response :forbidden
    assert_not_includes response.body, holder.name
    delete session_path
    sign_in(@owner)
    get edit_admin_rank_path(automatic, q: "Private", page: 2)
    assert_response :success
    assert_select "#rank-filter", count: 0
    assert_select "input[name=member_name]", count: 0
    assert_select ".rank-row", count: 0
    assert_select ".pages", count: 0
  end

  private

  def add_holder(name)
    create_member(name: name, rank: @rank)
  end

  def crew_name(number)
    format(number.even? ? "crew%02d" : "Crew%02d", number)
  end

  def populate
    @last = add_holder(crew_name(21))
    20.downto(1) { |index| add_holder(crew_name(index)) }
    add_holder("Unaffiliated")
  end
end
