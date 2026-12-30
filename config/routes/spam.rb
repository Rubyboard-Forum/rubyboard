namespace :admin do
  resource :spam_test, path: "spam/test", only: %i[show create]
  resources :spam_rules, path: "spam/rules", only: %i[index show update]
  resource :spam_settings, path: "spam", only: %i[show update]
end
