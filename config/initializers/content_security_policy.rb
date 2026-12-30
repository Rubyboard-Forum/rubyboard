Rails.application.config.content_security_policy do |policy|
  policy.default_src :self
  policy.object_src :none
  policy.frame_ancestors :none
  policy.frame_src "https://www.youtube-nocookie.com"
  policy.form_action :self
  policy.base_uri :none
end
