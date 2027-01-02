resources :saved_posts, only: %i[index update destroy], path: "saved-posts"
resources :topics, only: [] do
  resource :reading_place, only: :update, path: "reading" do
    put :unread
    put :through
  end
end
