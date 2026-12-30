resource :profile, only: [:edit, :update]
resource :password_change, path: "profile/password", only: [:edit, :update]
resource :notepad, path: "profile/notepad", only: [:edit, :update]
resource :personal_export, path: "profile/data", only: [:show, :create]
