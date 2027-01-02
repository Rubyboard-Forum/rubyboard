namespace :admin do
  resources :extensions, only: %i[index create edit update destroy] do
    resource :replacement, only: %i[show create], controller: "extension_replacements"
    resources :templates, only: %i[show update destroy], controller: "theme_templates" do
      member do
        get :preview, to: "theme_template_previews#sample"
        post :preview, to: "theme_template_previews#sample"
        post :restore
      end
      post :child, on: :collection
      patch :detach, on: :collection
    end
    member do
      get :download
      post :copy
      patch :configure
      patch :offer
      get :preview, to: "/boards#preview"
    end
    get "sample/:slug", action: :sample, on: :collection, as: :sample
  end
end
get "board-theme/:id", to: "board_themes#show", as: :board_theme, defaults: { format: :css }
get "board-theme/:id/art/:slot/:digest", to: "board_themes#image", as: :theme_image, format: false,
  constraints: { slot: /[a-z]+/, digest: /[a-f0-9]{64}/ }, defaults: { format: :png }
resources :rooms, only: [] do
  resources :lines, only: %i[index create destroy], controller: :chat_lines
end
get "club-diary/:id/:entry.ics", to: "club_event_calendars#show", as: :club_event_calendar, format: false,
  constraints: { id: /[1-9][0-9]*/, entry: /[a-f0-9]{64}/ }
