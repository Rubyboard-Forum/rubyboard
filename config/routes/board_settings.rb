namespace :admin do
  resource :board_settings, path: "settings", only: %i[show update]
end
