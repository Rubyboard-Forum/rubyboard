resources :posts, only: [] do
  resource :removal, only: %i[new create edit update]
end
get "moderation/log", to: "moderation_events#index", as: :moderation_log
