resources :posts, only: [] do
  resources :attachments, controller: :post_attachments, only: :show, format: false
end

namespace :admin do
  resources :attachments, only: %i[index update destroy] do
    post :inspect_file, on: :member, path: "download"
  end
end
