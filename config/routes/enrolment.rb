resource :registration, only: %i[new create]
resource :verification, only: %i[new create]
resource :password, only: %i[new create edit update]
resources :invitations, only: %i[index create destroy]
namespace :admin do
  resources :invitation_codes, only: %i[create destroy], constraints: { id: /[1-9]\d*/ }
end

resource :registration_settings, path: "admin/registration", only: %i[show update] do
  patch ":id/approve", action: :approve, as: :approve
  delete ":id", action: :reject, as: :reject
end
