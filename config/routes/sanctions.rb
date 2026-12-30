namespace :admin do
  resources :sanctions, only: %i[index show] do
    member do
      post :apply
      patch :lift
    end
  end
  resources :slow_modes, only: %i[edit update]
end

resources :posts, only: [] do
  resource :forum_ban, only: %i[new create]
end
resources :forum_bans, only: %i[index edit update], path: "moderation/forum-bans"
