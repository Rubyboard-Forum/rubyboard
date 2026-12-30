resources :posts, only: [] do
  resource :warning, only: %i[new create], controller: "post_warnings"
end
