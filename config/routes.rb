Rails.application.routes.draw do
  root "boards#show"
  Rubyboard::Addons.definitions.each_value do |addon|
    next unless addon.route_block
    scope path: "addons/#{addon.key}", as: "addon_#{addon.namespace}",
      defaults: { rubyboard_addon: addon.key } do
      addon.route_block.call(self)
    end
  end
  if Rails.env.production? || Rails.env.test?
    resource :owner_setup, path: "setup", only: %i[show create] do
      post :verify
    end
  end
  get "up", to: "health#show"
  get "robots.txt", to: "sitemaps#robots", as: :robots, format: false
  get "sitemap.xml", to: "sitemaps#show", as: :sitemap, format: false, defaults: { format: :xml }
  get "sitemap-:section-:number.xml", to: "sitemaps#part", as: :sitemap_part, format: false,
    defaults: { format: :xml }, constraints: { section: /topics|forums/, number: /[1-9][0-9]{0,4}/ }
  get "faq", to: "boards#faq", as: :faq
  get "latest.rss", to: "feeds#show", as: :public_feed, format: false, defaults: { format: :rss }
  post "mark-read", to: "boards#mark_read"
  get "new-posts", to: "topics#index"
  get "search", to: "boards#search"
  post "preview", to: "previews#create"
  resources :drafts, only: %i[index show destroy] do
    post :resume, on: :member
    get "files/:file_id", action: :download, on: :member, as: :download, format: false, constraints: { file_id: /[1-9]\d*/ }
  end
  resources :members, only: [:index, :show]
  get "imported/:source/:kind/:legacy_id", to: "import_links#show", as: :imported_link, constraints: { kind: /forum|topic|post|image|attachment/, legacy_id: /[1-9][0-9]*/ }
  %w[viewtopic viewforum showthread forumdisplay index download/file attachment].each do |legacy|
    get "#{legacy}.php", to: "import_links#legacy", format: false
  end
  # Stock MyBB rewrite rules and SMF's queryless board and topic links.
  legacy_number = /[1-9]\d{0,18}/
  scope controller: "import_links", action: "legacy", format: false,
    constraints: { fid: legacy_number, tid: legacy_number, pid: legacy_number, page: legacy_number } do
    get "forum-:fid(-page-:page).html", defaults: { legacy_script: "forumdisplay" }
    scope defaults: { legacy_script: "showthread" } do
      get "post-:pid.html"
      get "thread-:tid(-page-:page).html"
      get "thread-:tid-post-:pid.html"
      get "thread-:tid-:jump.html", constraints: { jump: /newpost|lastpost/ }
    end
    scope defaults: { legacy_script: "index" } do
      get "index.php/board,:board.html", constraints: { board: /[1-9]\d{0,18}(?:\.\d{1,19})?/ }
      get "index.php/topic,:topic.html", constraints: { topic: /[1-9]\d{0,18}(?:\.(?:msg\d{1,19}|\d{1,19}|new))?/ }
    end
  end
  resources :forums, only: [:show, :edit, :update] do
    post :mark_read, on: :member, path: "mark-read"
    resources :subforums, only: [:new, :create]
    resources :topic_prefixes, path: "prefixes", only: %i[index create update]
    resources :topics, only: [:new, :create]
  end
  resources :posts, only: :show do
    member do
      get :edit, to: "post_edits#edit"
      get :history, to: "post_edits#history"
      get :remove, to: "post_edits#remove"
      patch "", to: "post_edits#update"
      delete "", to: "post_edits#destroy"
    end
  end
  resources :topics, only: [:show, :edit, :update] do
    resource :label, path: "prefix", only: %i[edit update], controller: :topic_labels
    get :unread, on: :member
    get :activity, on: :member, defaults: { format: :json }
    resources :posts, only: :create
  end

  resource :session, only: [:new, :create, :destroy]
  resources :devices, only: [:destroy], controller: :sessions do
    delete :revoke_all, on: :collection
  end
  get "devices", to: "sessions#index", as: :sessions
  get "local-inbox", to: "local_mail#index", as: :local_mail if Rails.env.development?
  resources :topics, only: [] do
    resource :transfer, only: %i[new create], controller: :topic_transfers
    resource :reply_selection, only: %i[new create] do
      post :review
    end
  end
  resources :post_reviews, path: "moderation/first-posts", only: %i[index update] do
    post :selection, on: :collection
    post :decide, on: :collection
  end
  patch "my-submissions/:id/recover", to: "post_reviews#recover", as: :recover_post_review
  get "my-submissions", to: "post_reviews#mine", as: :my_submissions
  draw :discussion
  draw :discovery
  draw :printing
  draw :avatars
  draw :post_thanks
  draw :post_images
  draw :post_attachments
  draw :reports
  draw :moderator
  draw :removals
  draw :sanctions
  draw :staff_edits
  draw :post_warnings
  draw :administration
  draw :board_settings
  draw :spam
  draw :archive_claims
  draw :enrolment
  draw :lifecycle
  draw :second_factor
  draw :profile
  draw :following
  draw :polls
  draw :notification_mail
  draw :conversations
  draw :extensions
  draw :forum_rules
end
