scope "admin", controller: :administration do
  get "/", action: :index, as: :administration
  post "categories", action: :create_category, as: :admin_categories
  patch "categories/:id", action: :rename_category, as: :admin_category
  post "categories/:id/forums", action: :create_forum, as: :admin_forums
  patch "categories/:id/move", action: :move_category, as: :move_category
  patch "forums/:id/move", action: :move_forum, as: :move_forum
end

namespace :admin do
  resources :forums, only: [] do
    resource :removal, controller: :section_removals, only: %i[show destroy]
  end
  resources :categories, only: [] do
    resource :removal, controller: :section_removals, only: %i[show destroy]
  end
  resource :transfer, only: [:show, :create] do
    get :guide
    get :fields
    post :download
  end
  get "usage", to: "usage#show", as: :usage
  resources :report_reasons, only: %i[index new create edit update], constraints: { id: /[1-9]\d*/ }
  resources :imported_reasons, only: %i[index show], constraints: { id: /[1-9]\d*/ } do
    post :adopt, on: :member
  end
  resources :profile_fields, except: %i[new show], constraints: { id: /[1-9]\d*/ }
  resources :ranks, except: %i[new show] do
    member do
      post :assign
      delete "members/:member_id", action: :remove, as: :remove
    end
  end
  resources :groups, except: %i[new show] do
    resources :memberships, only: %i[create destroy]
  end
  resources :permissions, only: %i[index edit update]
  get "preview", to: "permissions#preview", as: :preview
end
