require "test_helper"

class BoardUsageTest < ActionDispatch::IntegrationTest
  setup do
    @previous = ENV.to_h.slice("RUBYBOARD_MEDIA_MIB", "RUBYBOARD_MAIL_LIMIT")
    ENV["RUBYBOARD_MEDIA_MIB"] = "1"
    ENV["RUBYBOARD_MAIL_LIMIT"] = "100"
    @owner = create_member(name: "Keeper", role: "owner")
    @user = create_member(name: "Photographer")
    topic = Category.create!(name: "Club").forums.create!(name: "Picnics").start_topic(@user, "Jams", "Private note")
    Avatar.create!(member: @user, jpeg_data: "a" * 2048)
    @image = PostImage.create!(member: @user, post: topic.posts.first, jpeg: "z" * 1024, alt_text: "Unpublished image description")
  end

  teardown do
    %w[RUBYBOARD_MEDIA_MIB RUBYBOARD_MAIL_LIMIT].each { |name| ENV[name] = @previous[name] }
  end

  test "guests and regular members cannot inspect the board, members can see their own allowance" do
    get admin_usage_path
    assert_redirected_to new_session_path
    sign_in(@user)
    get admin_usage_path
    assert_response :forbidden
    assert_not_includes response.body, "Outgoing mail"
    get edit_profile_path
    assert_select "meter[value='1024'][max=?]", PostImage::MEMBER_QUOTA.to_s
  end

  test "owner sees only aggregate usage and a separate reserve for account mail" do
    MailBudget.reserve!(90)
    sign_in(@owner)
    get admin_usage_path
    assert_response :success
    assert_select ".acp-main h1", "Storage & mail"
    assert_select "dt", text: "Private original image archive", count: 0
    assert_not_includes response.body, "docs/imports/native-media.md"
    assert_select ".acp-menu a[href=?][aria-current=page]", admin_usage_path
    assert_select "meter[value='3072'][max='1048576']"
    assert_select "meter[value='90'][max='100']"
    assert_select "dt", text: "Attempts left for alerts"
    assert_select "dd", text: "0"
    assert_includes response.body, "10% or less remaining"
    assert_not_includes response.body, @user.name
    assert_not_includes response.body, "Unpublished image description"
    assert_operator BoardUsage.new.database, :>, 0
    assert_equal MediaBudget.used, BoardUsage.new.media
    ENV.delete("RUBYBOARD_MEDIA_MIB")
    ENV.delete("RUBYBOARD_MAIL_LIMIT")
    get admin_usage_path
    assert_select "meter", count: 0
    assert_includes response.body, "No board limit"
  end

  test "originals affect the board total, with only an aggregate and offline instructions for the owner" do
    bytes = file_fixture("landscape.png").binread
    original = ImportedImageOriginal.store!(@image, bytes)
    team = Group.create!(name: "Review team")
    team.members << @user
    @image.post.topic.forum.forum_grants.create!(audience: "group", group: team, can_view: true, can_read: true, can_moderate: true)
    sign_in @user
    get admin_usage_path
    assert_response :forbidden
    assert_not_includes response.body, "docs/imports/native-media.md"
    get edit_profile_path
    assert_select "meter[value='1024'][max=?]", PostImage::MEMBER_QUOTA.to_s
    assert_not_includes response.body, "docs/imports/native-media.md"

    delete session_path
    sign_in @owner
    queries = []
    listener = lambda do |*args|
      sql = args.last[:sql]
      queries << sql if sql.match?(/\ASELECT .* FROM "imported_image_originals"/i)
    end
    ActiveSupport::Notifications.subscribed(listener, "sql.active_record") { get admin_usage_path }
    assert_response :success
    assert queries.any?
    queries.each { |sql| assert_match(/\ASELECT SUM\(.*byte_size.*\) FROM "imported_image_originals"/i, sql) }
    assert_select "meter[value=?][max='1048576']", (3072 + bytes.bytesize).to_s
    assert_select "dt", "Private original image archive"
    assert_select ".usage-panel p", /stay private, count against the board’s media allowance and can be removed offline/
    assert_select ".usage-panel code", "docs/imports/native-media.md"
    assert_select ".usage-panel a", count: 1
    assert_select ".usage-panel a[href=?]", admin_attachments_path, text: "Imported files"
    assert_select ".usage-panel img, .usage-panel form", count: 0
    [original.sha256, original.binding_digest, original.encoded_data, @user.name, @image.alt_text].each do |private_value|
      assert_not_includes response.body, private_value
    end
  end

  test "Spanish owners see localized quotas, original image policy, mail reserve and backup status" do
    @owner.update!(locale: "es-ES")
    sign_in @owner
    get admin_usage_path
    assert_select ".acp-main h1", "Almacenamiento y correo"
    assert_not_includes response.body, "docs/imports/native-media.md"
    original = ImportedImageOriginal.store!(@image, file_fixture("landscape.png").binread)
    MailBudget.reserve!(90)
    get admin_usage_path
    assert_response :success
    assert_select ".usage-panel h2", "Almacenamiento multimedia"
    assert_select "meter[aria-label=?][value=?]", "Todos los archivos multimedia", (3072 + original.byte_size).to_s
    assert_select "dt", "Archivo privado de imágenes originales"
    assert_select "p", /se mantienen privados, cuentan para la cuota multimedia del foro y se pueden eliminar sin conexión/
    assert_select "code", "docs/imports/native-media.md"
    assert_select ".usage-panel a[href=?]", admin_attachments_path, text: "Archivos importados"
    assert_select ".usage-panel h2", "Correo saliente · #{MailBudget.period} UTC"
    assert_select "meter[aria-label=?][value='90']", "Intentos de envío"
    assert_select "b", "Queda un 10 % o menos"
    assert_select "dt", "Intentos disponibles para alertas"
    assert_select ".usage-panel h2", "Base de datos y copias de seguridad"
    assert_select "dt", "Última copia de seguridad local"
    assert_select "dd", "Solo en producción"
    assert_no_match(/translation_missing|Outgoing mail|Private original image archive|Production only/, response.body)
    ENV.delete("RUBYBOARD_MEDIA_MIB")
    ENV.delete("RUBYBOARD_MAIL_LIMIT")
    get admin_usage_path
    assert_select "meter", count: 0
    assert_select "dd", "Sin límite del foro"
    assert_select "p", /solo se registra si el responsable del servidor establece un límite mensual/
  end
end
