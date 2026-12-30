%w[subscription bookmark].each do |kind|
  get kind.pluralize, to: "topic_follows#index", as: kind.pluralize, defaults: { kind: kind }
  resources :topics, only: [] do
    resource kind, only: %i[update destroy], controller: :topic_follows, defaults: { kind: kind }
  end
end

resource :alert_settings, path: "alerts/settings", controller: "alert_settings", only: %i[show update]
resources :alerts, only: :index do
  get :earlier, on: :collection
  patch :read_all, on: :collection
end

resources :forums, only: [] do
  resource :watch, only: %i[update destroy], controller: :forum_watches
end
