require "test_helper"

class FormProtectionTest < ActionDispatch::IntegrationTest
  test "registration works with Rails CSRF protection enabled and rejects a missing token" do
    original = ActionController::Base.allow_forgery_protection
    begin
      ActionController::Base.allow_forgery_protection = true
      get new_registration_path
      assert_response :success
      assert_equal "strict-origin", response.headers["Referrer-Policy"]
      form_token = css_select("form[action='/verification'] input[name=authenticity_token]").first["value"]
      assert_no_difference "Invitation.count" do
        post verification_path, params: { email: "one@example.test" }, headers: { "Origin" => "http://www.example.com" }
        assert_response 422
      end
      assert_difference "Invitation.count" do
        post verification_path, params: { email: "one@example.test", authenticity_token: form_token },
          headers: { "Origin" => "http://www.example.com" }
        assert_redirected_to new_verification_path
      end
    ensure
      ActionController::Base.allow_forgery_protection = original
    end
  end
end
