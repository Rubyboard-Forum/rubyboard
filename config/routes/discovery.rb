resources :saved_searches, path: "saved-searches", only: %i[index show create destroy]
resources :forums, only: [] do
  resource :mute, only: %i[update destroy], controller: "forum_mutes"
end
