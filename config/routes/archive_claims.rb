resources :forum_artworks, path: "artwork", only: :show, constraints: { id: /[1-9]\d*/ }
get "artwork.css", to: "forum_artworks#styles", as: :smiley_styles, format: false

namespace :admin do
  get "transfer/reasons/:id.txt", to: "reason_texts#show", as: :reason_text,
    constraints: { id: /[1-9]\d*/ }, format: false
  resources :imported_ranks, path: "transfer/history/:source/ranks", only: %i[index show update],
    constraints: { id: /[1-9]\d*/ }
  get "transfer/history/:source/artwork", to: "forum_artworks#index", as: :forum_artworks
  resources :forum_artworks, path: "transfer/artwork", only: :update do
    get :preview, on: :member
  end
  resources :import_audits, only: :show, path: "transfer/history"
  get "transfer/history/:source/statistics", to: "imported_activities#show", as: :imported_activity
  get "transfer/history/:source/statistics/:catalog.csv", to: "imported_activities#download",
    as: :download_imported_activity, constraints: { catalog: /[a-f0-9]{32}/ }, format: false
  get "transfer/history/:source/smileys", to: "imported_smileys#index", as: :imported_smileys
  get "transfer/history/:source/smileys/:catalog.jsonl", to: "imported_smileys#download",
    as: :download_imported_smileys, constraints: { catalog: /[a-f0-9]{32}/ }, format: false
  get "transfer/history/:source/notices", to: "imported_notices#index", as: :imported_notices
  get "transfer/history/:source/notices/:catalog.txt", to: "imported_notices#download",
    as: :download_imported_notice, constraints: { catalog: /[a-f0-9]{32}/ }, format: false
  get "transfer/history/:source/calendar", to: "imported_calendars#show", as: :imported_calendar
  get "transfer/history/:source/help", to: "imported_help#index", as: :imported_help
  get "transfer/history/:source/reports/reopen", to: "historical_reports#index", as: :historical_reports
  post "transfer/history/:source/reports/reopen/preview", to: "historical_reports#preview", as: :preview_historical_reports
  post "transfer/history/:source/reports/reopen", to: "historical_reports#create"
  get "transfer/history/:source/records", to: "imported_histories#index", as: :imported_histories
  get "transfer/history/:source/access/compare", to: "import_access_comparisons#show", as: :import_access_comparison
  get "transfer/history/:source/access/rehearsal", to: "import_access_rehearsals#show", as: :import_access_rehearsal
  post "transfer/history/:source/access/rehearsal/preview", to: "import_access_rehearsals#preview", as: :preview_import_access_rehearsal
  post "transfer/history/:source/access/rehearsal", to: "import_access_rehearsals#create"
  get "transfer/history/:source/access", to: "import_access#show", as: :import_access
  get "transfer/history/:source/settings", to: "imported_site_settings#show", as: :imported_site_setting
  patch "transfer/history/:source/settings", to: "imported_site_settings#update"
  resources :archive_identities, path: "transfer/accounts", only: %i[index update destroy]
end
resource :archive_claim, path: "claim", only: %i[new create]
