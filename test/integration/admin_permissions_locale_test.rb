require "test_helper"

class AdminPermissionsLocaleTest < ActionDispatch::IntegrationTest
  setup do
    @owner = create_member(name: "Organiser", role: "owner", locale: "es-ES")
    @member = create_member(name: "River", locale: "es-ES")
    @group = Group.create!(name: "Equipo & rutas")
    @category = Category.create!(name: "Club")
    @forum = @category.forums.create!(name: "Noticias")
    @child = @category.forums.create!(name: "Taller", parent: @forum)
  end

  test "Spanish owners see translated modes and matrix labels with original permission identifiers" do
    sign_in @owner
    get admin_permissions_path
    assert_response :success
    assert_select "h1", "Permisos del foro"
    assert_select "#forum_#{@forum.id} span", "Heredar"
    assert_select "#forum_#{@forum.id} a[aria-label=?]", "Editar los permisos de Noticias"
    get edit_admin_permission_path(@child)
    assert_response :success
    assert_select "h1", "Permisos de Taller"
    assert_select "select[name=access_mode] option", count: 5
    assert_equal Admin::PermissionsController::MODE_NAMES.keys, css_select("select[name=access_mode] option").map { |option| option["value"] }
    assert_equal ["Heredar", "Público", "Solo miembros", "Solo propietarios", "Grupos seleccionados"], css_select("select[name=access_mode] option").map(&:text)
    assert_select ".acp-note a[href=?]", edit_admin_permission_path(@forum), text: "Noticias"
    assert_select ".acp-rights-head strong", count: 7
    assert_equal ["Destinatarios", "Ver", "Leer", "Nuevo tema", "Responder", "Editar propios", "Moderar"], css_select(".acp-rights-head strong").map(&:text)
    assert_select "[role=group][aria-label=Invitados] input[name='rules[guests][view]'][aria-label=?]", "Invitados · Ver"
    assert_select "[role=group][aria-label=Miembros] input[name='rules[members][reply]'][aria-label=?]", "Miembros · Responder"
    assert_select "input[name=?][aria-label=?]", "rules[group_#{@group.id}][moderate]", "Equipo & rutas · Moderar"
    assert_select "input[type=submit][value=?]", "Guardar permisos"
    assert_no_match(/translation_missing|Who can access this forum\?|Selected groups/, response.body)

    revision = css_select("input[name=revision]").first["value"]
    @owner.update!(locale: "en")
    get edit_admin_permission_path(@child)
    assert_select "h1", "Permissions for Taller"
    assert_equal revision, css_select("input[name=revision]").first["value"]
    @owner.update!(locale: "es-ES")
    @group.destroy!
    get edit_admin_permission_path(@child)
    assert_select ".acp-no-groups a[href=?]", admin_groups_path, text: "Crea un grupo"
  end

  test "Spanish preview explains inherited, group, owner, guest, parent and posting restrictions" do
    @forum.update!(access_mode: "groups")
    @group.memberships.create!(member: @member)
    @forum.forum_grants.create!(audience: "group", group: @group, can_view: true, can_read: true, can_reply: true)
    explicit = @category.forums.create!(name: "Explícito", parent: @child, access_mode: "public")
    other = @category.forums.create!(name: "Abierto", access_mode: "public")
    other.forum_grants.create!(audience: "members", can_view: true, can_read: true)
    post = @forum.start_topic(@member, "Prueba", "Texto").posts.first
    event = ModerationEvent.create!(actor: @owner, forum: @forum, target_type: "Post", target_id: post.id,
      action: "forum_ban", reason: "Synthetic reason")
    ForumBan.create!(forum: @forum, member: @member, moderation_event: event)
    sign_in @owner
    get admin_preview_path(member_name: @member.name)
    assert_response :success
    assert_select "h1", "Vista previa del acceso"
    assert_select ".acp-subheading", "Acceso de River"
    assert_select "#forum_#{@forum.id} .acp-yes", count: 2
    assert_select "#forum_#{@forum.id} .acp-no", count: 4
    assert_select "#forum_#{@child.id} .acp-yes", count: 3
    assert_select "#forum_#{explicit.id} .acp-yes", count: 3
    assert_select "summary", "¿Por qué tiene este acceso?"
    assert_select ".permission-why", /El grupo Equipo & rutas concede Ver, Leer, Responder/
    assert_select ".permission-why", /Heredado de Noticias\./
    assert_select ".permission-why", /Origen de las reglas: Noticias\./
    assert_select ".permission-why", /La restricción del foro superior Taller elimina los permisos: Nuevo tema, Editar propios\./
    assert_select ".permission-why", /La restricción de publicación vigente elimina los permisos: Responder\./
    assert_select ".permission-why", /Fila de permisos de miembros/
    assert_select ".acp-yes b", "Sí"
    assert_no_match(/translation_missing|Why this access\?|Rule source:/, response.body)

    get admin_preview_path
    assert_select ".acp-subheading", "Acceso de un invitado"
    assert_select "#forum_#{@forum.id} .acp-no", count: 6
    assert_select ".permission-why", /Este modo excluye al lector \(sin permisos\)/
    get admin_preview_path(member_name: @owner.name)
    assert_select ".permission-why", /Propietario del foro/
    assert_select "#forum_#{@forum.id} .acp-yes", count: 6
    get admin_preview_path(member_name: "unknown")
    assert_response :unprocessable_content
    assert_select "[role=status].alert", "Escribe el nombre de un miembro activo o déjalo en blanco para comprobar el acceso de un invitado."
    assert_select ".acp-rights", count: 0
  end

  test "Spanish errors, signed confirmation and stale revisions preserve actual guest access" do
    @forum.update!(access_mode: "staff")
    sign_in @owner
    stale_fields = permission_fields("public")
    Group.create!(name: "Nuevos")
    patch admin_permission_path(@forum), params: stale_fields
    assert_response :conflict
    assert_select "[role=alert]", /Los permisos o los grupos han cambiado mientras editabas/
    assert_equal "staff", @forum.reload.access_mode
    fields = permission_fields("public")
    malformed = fields.deep_dup
    malformed[:rules]["guests"].delete("read")
    patch admin_permission_path(@forum), params: malformed
    assert_response :unprocessable_content
    assert_select "[role=alert]", /Los ajustes de permisos no son válidos/
    invalid_grant = fields.deep_dup
    invalid_grant[:rules]["guests"].merge!("view" => "0", "read" => "1", "reply" => "1", "moderate" => "1")
    patch admin_permission_path(@forum), params: invalid_grant
    assert_response :unprocessable_content
    assert_select "[role=alert]", /Para leer, también es necesario poder ver el foro/
    assert_select "[role=alert]", /Los invitados solo pueden ver y leer/
    assert_select "[role=alert]", /Solo se pueden conceder permisos de moderación a un grupo/
    assert_no_match(/ and /, css_select("[role=alert]").first.text)
    assert_equal "staff", @forum.reload.access_mode
    assert_empty @forum.forum_grants

    fields = permission_fields("public")
    patch admin_permission_path(@forum), params: fields
    assert_response :success
    assert_select "h1", "Revisar el acceso público de Noticias"
    assert_select ".access-diff", count: 2
    assert_select ".access-diff", /Taller Antes: Oculto Después: Ver, Leer/
    assert_select "input[name=access_mode][value=public]"
    assert_select "input[type=submit][value=?]", "Confirmar el cambio de permisos"
    assert_equal "staff", @forum.reload.access_mode
    refute ForumAccess.new(nil).allowed?(@child, :read)
    token = css_select("input[name=confirmation]").first["value"]
    new_child = @category.forums.create!(name: "Nuevo", parent: @forum)
    patch admin_permission_path(@forum), params: fields.merge(confirmation: token)
    assert_response :conflict
    assert_select "[role=alert]", "Los permisos han cambiado. Revisa la comparación actual."
    assert_select ".access-diff", count: 3
    refute ForumAccess.new(nil).allowed?(new_child, :read)
    token = css_select("input[name=confirmation]").first["value"]
    # The display language is deliberately outside the signed rule/diff.
    @owner.update!(locale: "en")
    patch admin_permission_path(@forum), params: fields.merge(confirmation: token)
    assert_response :see_other
    assert_equal "Permissions saved.", flash[:notice]
    assert ForumAccess.new(nil).allowed?(@child, :read)
    assert ForumAccess.new(nil).allowed?(new_child, :read)
  end

  test "English labels and model error messages remain available and unauthorized Spanish readers remain excluded" do
    Admin::PermissionsController::MODE_NAMES.each do |mode, english|
      assert_equal english, I18n.t!("admin_permissions.modes.#{mode}", locale: :en)
      assert I18n.exists?("admin_permissions.modes.#{mode}", :"es-ES", fallback: false)
    end
    Admin::PermissionsController::RIGHTS.each do |right, english|
      assert_equal english, I18n.t!("admin_permissions.rights.#{right}", locale: :en)
      assert I18n.exists?("admin_permissions.rights.#{right}", :"es-ES", fallback: false)
    end
    grant = @forum.forum_grants.build(audience: "members", can_reply: true)
    I18n.with_locale(:en) do
      refute grant.valid?
      assert_includes grant.errors.full_messages, "Posting and moderation require read access."
    end
    I18n.with_locale(:"es-ES") do
      refute grant.valid?
      assert_includes grant.errors.full_messages, "Para publicar y moderar es necesario poder leer el foro."
    end
    sign_in @member
    [admin_permissions_path, edit_admin_permission_path(@forum), admin_preview_path].each do |url|
      get url
      assert_response :forbidden
      assert_not_includes response.body, @group.name
    end
  end

  private

  def permission_fields(mode)
    get edit_admin_permission_path(@forum)
    assert_response :success
    rules = {}
    css_select("input[name^='rules']").each do |input|
      next if input["type"] == "checkbox" && !input["checked"]
      key, right = input["name"].scan(/\[([^\]]+)\]/).flatten
      (rules[key] ||= {})[right] = input["value"]
    end
    { access_mode: mode, rules: rules, revision: css_select("input[name=revision]").first["value"] }
  end
end
