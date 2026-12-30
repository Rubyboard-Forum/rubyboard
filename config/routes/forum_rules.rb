resources :forums, only: [] do
  resource :rules, only: :show, controller: :forum_rules
end
namespace :admin do
  resources :forum_rules, only: %i[index new create edit update destroy] do
    member do
      post :publish
      post :withdraw
    end
  end
end
