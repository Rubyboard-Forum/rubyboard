get "messages/thread-root/:kind/:id", to: "mail_thread_roots#show", as: :mail_thread_root,
  constraints: { kind: /message|mail_item/, id: /[1-9]\d*/ }
constraints side: /direct|received|sent/, id: /[1-9]\d*/ do
  get "messages/copies/:side/:id", to: "message_copies#show", as: :message_copy
  delete "messages/copies/:side/:id", to: "message_copies#destroy"
end
resources :imported_inbox_records, path: "messages/earlier-settings", only: %i[index show destroy],
  constraints: { id: /[1-9]\d*/ }
resources :imported_mail_drafts, path: "messages/unsent", only: %i[index show destroy], constraints: { id: /[1-9]\d*/ }
resources :imported_mail_folders, path: "messages/imported/folders", only: :destroy, constraints: { id: /[1-9]\d*/ }
resources :imported_messages, path: "messages/imported", only: %i[index show] do
  resources :mail_files, path: "files", controller: :imported_mail_files, only: :show, format: false,
    constraints: { imported_message_id: /[1-9]\d*/, id: /[1-9]\d*/ }
end
resources :conversations, path: "messages", only: %i[index new create show] do
  post :reply, on: :member
end
resources :message_blocks, path: "message-blocks", only: %i[index create destroy]
put "messages/:id/archive", to: "conversation_preferences#archive", as: :conversation_archive
delete "messages/:id/archive", to: "conversation_preferences#unarchive"
put "messages/:id/ignore", to: "conversation_preferences#ignore", as: :conversation_ignore
delete "messages/:id/ignore", to: "conversation_preferences#unignore"
put "ignore-member/:id", to: "member_ignores#update", as: :member_ignore
delete "ignore-member/:id", to: "member_ignores#destroy"
resources :message_reports, path: "message-reports", only: %i[new index create show update] do
  get :mine, on: :collection
end
resources :member_contacts, path: "contacts", only: %i[index update destroy]
