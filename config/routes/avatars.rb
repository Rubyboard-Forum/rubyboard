resource :avatar, path: "profile/avatar", only: %i[edit update destroy]
get "members/:member_id/avatar/:version", to: "avatars#show", as: :member_avatar, format: false,
  constraints: { member_id: /[1-9]\d{0,18}/, version: /[0-9a-f]{24}/ }
