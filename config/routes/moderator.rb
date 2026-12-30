get "moderation", to: "moderation/center#show", as: :moderation_center
patch "moderation/first-posts/:id/withdraw", to: "post_reviews#withdraw", as: :withdraw_post_review

get "moderation/spam-cleanup", to: "moderation/spam_cleanup#index", as: :spam_cleanup
post "moderation/spam-cleanup/selection", to: "moderation/spam_cleanup#selection", as: :spam_cleanup_selection
post "moderation/spam-cleanup", to: "moderation/spam_cleanup#create"
resources :spam_cleanup_batches, path: "moderation/spam-batches", controller: "moderation/spam_cleanup_batches", only: %i[index show] do
  patch :undo, on: :member
end
