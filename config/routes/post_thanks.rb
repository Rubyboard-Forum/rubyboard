resources :posts, only: [] do
  resource :thank, only: %i[update destroy], controller: :post_thanks
end
