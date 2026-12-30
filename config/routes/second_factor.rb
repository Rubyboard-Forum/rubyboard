resource :two_factor, path: "two-factor", only: %i[new create]
resource :authenticator_recovery_codes, path: "profile/authenticator-recovery-codes", only: %i[show create]
