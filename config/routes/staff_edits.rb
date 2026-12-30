resources :staff_posts, path: "moderation/posts", only: %i[edit update], controller: :staff_edits

resources :posts, only: [] do
  resource :edit_lock, only: %i[edit update], controller: :post_edit_locks
end
