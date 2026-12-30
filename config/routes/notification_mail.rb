resource :notification_mail, path: "alerts/email", controller: "notification_mail", only: %i[show update] do
  get :unsubscribe
  post :stop
  post :deliver if Rails.env.development?
end
