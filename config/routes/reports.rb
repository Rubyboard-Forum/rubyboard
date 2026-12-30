resources :posts, only: [] do
  resources :reports, only: %i[new create]
end
resources :reports, only: :index do
  member do
    post :appeal
    patch :read
  end
end
namespace :moderation do
  resources :reports, only: %i[index show] do
    member do
      patch :claim
      patch :release
      post :note
      patch :resolve
      patch :review
    end
  end
end
