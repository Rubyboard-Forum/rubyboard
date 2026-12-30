resource :password_recovery, path: "recover-password", only: %i[new create]
resource :password_recovery_codes, path: "profile/recovery-codes", only: %i[show create]
resource :account_closure, path: "profile/close-account", only: %i[show destroy]
