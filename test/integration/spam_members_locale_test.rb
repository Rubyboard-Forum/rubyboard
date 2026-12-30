require "test_helper"

class SpamMembersLocaleTest < ActionDispatch::IntegrationTest
  include ActionMailer::TestHelper

  setup do
    @registration_override = ENV.delete("RUBYBOARD_REGISTRATION")
    @owner = create_member(name: "Owner", role: "owner")
    @writer = create_member(name: "Writer", locale: "es-ES")
    @peer = create_member(name: "Peer")
    @forum = Category.create!(name: "Club").forums.create!(name: "General")
    @topic = @forum.start_topic(@owner, "Meetup", "Welcome")
    @settings = SpamSetting.current
  end

  teardown do
    ENV["RUBYBOARD_REGISTRATION"] = @registration_override
  end

  test "signup abuse notices in the selected default locale retain their behavior and signals" do
    spanish_default do
      RegistrationSetting.configure!("automatic")
      get new_registration_path
      assert_select "div[hidden] label", text: "Deja este campo vacío"
      assert_no_difference "Member.count" do
        post registration_path, params: credentials.merge(registration_note: "robot")
        assert_response :unprocessable_content
        assert_includes response.body, "Borra lo que se haya rellenado automáticamente"
      end
      assert_equal 1, signal_total("registration", "honeypot")

      RegistrationSetting.configure!("open")
      @settings.update!(email_domains: "example.test", signup_attempts: 1)
      assert_no_emails do
        post verification_path, params: { email: "guest@example.test" }
        assert_redirected_to new_registration_path
        follow_redirect!
        assert_includes response.body, "Utiliza otro proveedor de correo electrónico"
      end
      assert_equal 1, signal_total("registration", "email_domain")
      assert_no_emails do
        post verification_path, params: { email: "guest@else.example" }
        assert_response :too_many_requests
        assert_equal "600", response.headers["Retry-After"]
        assert_includes response.body, "Vuelve a intentarlo en diez minutos."
      end
      assert_equal 1, signal_total("registration", "signup_rate")
    end
  end

  test "paused posting uses the default or member language in the controller exception handler" do
    spanish_default do
      BoardSetting.current.update!(read_only: true)
      get new_registration_path
      assert_includes response.body, "El registro está en pausa"
      post verification_path, params: { email: "guest@example.test" }
      assert_response :unprocessable_content
      assert_select "html[lang=es-ES]"
      assert_select "h1", text: "Límites de publicación"
      assert_includes response.body, "Las publicaciones están en pausa."
    end
    sign_in(@writer)
    poll = Poll.create!(topic: @topic, member: @owner, question: "When?", options: %w[Early Late])
    assert_no_difference "PollVote.count" do
      post poll_votes_path(poll.topic), params: { choice: 1 }
      assert_response :unprocessable_content
      assert_select "html[lang=es-ES]"
      assert_select "h1", text: "Límites de publicación"
      assert_includes response.body, "Las publicaciones están en pausa."
    end
  end

  test "signature, post and review messages use Spanish with unchanged activity reasons" do
    @settings.update!(phrases: "bad phrase", domains: "spam.example", new_member_links: 1)
    sign_in(@writer)
    assert_no_changes -> { @writer.reload.signature } do
      patch profile_path, params: { member: { signature: "The bad phrase" } }
      assert_response :unprocessable_content
      assert_includes response.body, "El texto nuevo coincide con una regla antispam"
      patch profile_path, params: { member: { signature: "https://a.example https://b.example" } }
      assert_response :unprocessable_content
      assert_includes response.body, "hasta una dirección web al editar."
    end
    assert_equal 1, signal_total("profile", "phrase")
    assert_equal 1, signal_total("profile", "links")

    image = Rack::Test::UploadedFile.new(Rails.root.join("test/fixtures/files/landscape.png"), "image/png")
    assert_no_difference %w[Post.count PostImage.count PostReview.count] do
      post topic_posts_path(@topic), params: publication("See https://spam.example").merge(image: image, alt_text: "Landscape")
      assert_response :unprocessable_content
      assert_includes response.body, "Este mensaje necesita revisión."
      assert_includes response.body, "No se ha guardado la foto."
    end
    assert_equal 1, signal_total("image_post", "domain")
    post topic_posts_path(@topic), params: publication("See https://spam.example")
    assert_redirected_to my_submissions_path
    follow_redirect!
    assert_includes response.body, "Tu mensaje está pendiente de revisión por parte de moderación."
    assert_equal "domain", PostReview.pending.sole.spam_signal
    post topic_posts_path(@topic), params: publication("Another new message")
    assert_response :unprocessable_content
    assert_includes response.body, "Todavía tienes un mensaje pendiente de revisión."
  end

  test "private message and chat abuse errors use the sender language with stable status codes" do
    room = BoardExtension.install!(BoardExtension.sample("live-chat"))
    room.switch!(true)
    @settings.update!(domains: "spam.example", new_chat_limit: 1, new_member_links: 1)
    sign_in(@writer)
    assert_no_difference "PrivateMessage.count" do
      post conversations_path, params: { recipient_id: @peer.id, body: "https://spam.example", submission_key: SecureRandom.hex(16) }
      assert_response :unprocessable_content
      assert_includes response.body, "Una dirección web coincide con una regla antispam"
      post conversations_path, params: { recipient_id: @peer.id, body: "https://a.example https://b.example", submission_key: SecureRandom.hex(16) }
      assert_response :unprocessable_content
      assert_includes response.body, "hasta una dirección web a la vez."
    end
    assert_equal 1, signal_total("message", "domain")
    assert_equal 1, signal_total("message", "links")
    post room_lines_path(room), params: { body: "Welcome" }, xhr: true
    assert_response :no_content
    post room_lines_path(room), params: { body: "A new line" }, xhr: true
    assert_response :unprocessable_content
    assert_equal "Espera un minuto antes de enviar más mensajes en el chat.", response.body
    assert_equal 1, signal_total("chat", "chat_rate")

    # The framework-level request limit still applies independently of the
    # optional newcomer controls and its rescue handler restores the locale.
    23.times do
      post room_lines_path(room), params: { body: "A new line" }, xhr: true
      assert_response :unprocessable_content
    end
    post room_lines_path(room), params: { body: "A new line" }, xhr: true
    assert_response :too_many_requests
    assert_equal "600", response.headers["Retry-After"]
    assert_equal "Demasiadas solicitudes. Espera diez minutos antes de volver a intentarlo.", response.body
  end

  test "forum waiting hints localize singular and plural without changing saved drafts or retry headers" do
    freeze_time
    @forum.update!(slow_mode_seconds: 60)
    sign_in(@writer)
    get topic_path(@topic)
    assert_includes response.body, "Modo lento · Un mensaje cada 60 segundos en este foro."
    post topic_posts_path(@topic), params: publication("A first message")
    assert_response :see_other
    second = publication("A second message")
    post topic_posts_path(@topic), params: second, as: :json
    assert_response :too_many_requests
    assert_equal "60", response.headers["Retry-After"]
    assert_equal "El modo lento está activo. Espera 60 segundos antes de publicar en este foro. Se ha guardado tu borrador.", response.parsed_body.fetch("error")
    travel 59.seconds do
      post topic_posts_path(@topic), params: second.merge(draft_version: Draft.sole.version), as: :json
      assert_response :too_many_requests
      assert_equal "1", response.headers["Retry-After"]
      assert_includes response.parsed_body.fetch("error"), "Espera 1 segundo antes de publicar"
    end
    assert_equal "A second message", Draft.sole.body
  end

  test "English and British-English fallback retain original copy and numeric limits" do
    @settings.update!(new_member_links: 1)
    %i[en en-GB].each do |locale|
      I18n.with_locale(locale) do
        error = assert_raises(SpamProtection::Blocked) do
          SpamProtection.check_edit!(@writer, nil, "https://a.example https://b.example")
        end
        assert_equal "links", error.signal
        assert_equal "New members can add up to 1 web addresses when editing.", error.message
      end
    end
    assert_equal "Slow mode is on. Wait 1 second before posting in this forum.", I18n.t("spam_members.slow_mode_wait", locale: :en, count: 1)
    assert_equal "Slow mode is on. Wait 2 seconds before posting in this forum.", I18n.t("spam_members.slow_mode_wait", locale: :en, count: 2)
  end

  test "baseline posting and message limits remain localized when extra protection is disabled" do
    @settings.update!(enabled: false)
    BoardSetting.current.update!(posts_per_minute: 1, links_per_post: 0)
    sign_in(@writer)
    assert_no_difference "Post.count" do
      post topic_posts_path(@topic), params: publication("https://a.example")
      assert_response :unprocessable_content
      assert_includes response.body, "Este foro permite hasta 0 direcciones web por mensaje."
    end
    post topic_posts_path(@topic), params: publication("An ordinary reply")
    assert_response :see_other
    post topic_posts_path(@topic), params: publication("Another ordinary reply")
    assert_response :too_many_requests
    assert_equal "60", response.headers["Retry-After"]
    assert_includes response.body, "Demasiados mensajes en un minuto."
    5.times do |i|
      post conversations_path, params: { recipient_id: @peer.id, body: "Message #{i}", submission_key: SecureRandom.hex(16) }
      assert_response :see_other
    end
    assert_no_difference "PrivateMessage.count" do
      post conversations_path, params: { recipient_id: @peer.id, body: "Message 6", submission_key: SecureRandom.hex(16) }
      assert_response :unprocessable_content
      assert_includes response.body, "Puedes enviar cinco mensajes por minuto y 60 en 24 horas."
    end
    assert_empty SpamActivity.all
  end

  private

  def spanish_default
    former = I18n.default_locale
    I18n.default_locale = :"es-ES"
    yield
  ensure
    I18n.default_locale = former
  end

  def signal_total(surface, signal)
    SpamActivity.recent.where(surface: surface, signal: signal).sum(:total)
  end

  def publication(body)
    { body: body, submission_key: SecureRandom.uuid }
  end

  def credentials
    { name: "Joiner", password: "a good passphrase", password_confirmation: "a good passphrase" }
  end
end
