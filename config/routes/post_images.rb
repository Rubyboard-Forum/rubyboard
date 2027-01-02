resources :draft_photos, path: "draft-photos", only: :show, format: false

resources :personal_photos, path: "profile/photos", only: :index

resources :posts, only: [] do
  resources :images, only: %i[show create edit update destroy], controller: :post_images do
    get :thumbnail, on: :member, to: "community_photo_thumbnails#show"
  end
end
