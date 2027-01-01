Rails.application.routes.draw do
  post "core/auth/start" => "core/auth#start", as: :core_login
  get "core/auth/callback" => "core/auth#callback"
  get "up" => "rails/health#show"
  post "core/v1/execution-snapshot" => "core/execution#create"
  post "core/v1/execution-authorization/check" => "core/execution#check_authorization"
  get "core/v1/runtime-context/:resource_id/:revision_id" => "core/execution#runtime_context",
    defaults: { format: :json }, constraints: { resource_id: /[1-9][0-9]{0,18}/, revision_id: /[1-9][0-9]{0,18}/ }
  post "core/v1/execution-media/:job_id" => "core/execution#bind_media"
  get "core/v1/execution-media/:job_id/original" => "core/execution#original_media"
  get "core/v1/authz-events" => "core/execution#authz_events"
  get "core/v1/me" => "core/media#me"
  get "core/v1/build-info" => "core/preferences#build_info"
  get "core/v1/me/preferences" => "core/preferences#show"
  post "core/v1/me/preferences" => "core/preferences#update"
  get "core/v1/ingestions" => "core/media#ingestions"
  get "core/v1/ingestions/:id" => "core/media#show_ingestion"
  post "core/v1/ingestions" => "core/media#create_ingestion"
  get "core/v1/posts" => "core/media#posts"
  get "core/v1/posts/:post_id" => "core/media#show_post",
    constraints: { post_id: /[1-9][0-9]{0,18}/ }
  get "core/v1/posts/:post_id/preview" => "core/media#preview",
    constraints: { post_id: /[1-9][0-9]{0,18}/ }
  get "core/v1/posts/:post_id/analysis-source" => "core/media#analysis_source", defaults: { format: :json }
  post "core/v1/analysis-sources" => "core/media#analysis_sources", defaults: { format: :json }
  get "core/v1/posts/:post_id/original" => "core/media#original",
    constraints: { post_id: /[1-9][0-9]{0,18}/ }
  post "core/v1/posts/:post_id/tags/additive" => "core/media#add_tags",
    constraints: { post_id: /[1-9][0-9]{0,18}/ }
  post "core/v1/posts/:post_id/favorite" => "core/media#favorite", constraints: { post_id: /[1-9][0-9]{0,9}/ }
  get "core/v1/trash" => "core/trash#index"
  post "core/v1/posts/:post_id/soft-delete" => "core/trash#soft_delete", constraints: { post_id: /[1-9][0-9]{0,18}/ }
  post "core/v1/trash/:post_id/restore" => "core/trash#restore", constraints: { post_id: /[1-9][0-9]{0,18}/ }
  get "core/v1/tags" => "core/media#tags"
  { "pools" => "manual", "smart-collections" => "smart" }.each do |path, kind|
    scope "core/v1/#{path}", controller: "core/collections", defaults: { format: :json, collection_kind: kind } do
      get "", action: :index
      post "", action: :create
      get ":id", action: :show, constraints: { id: /[1-9][0-9]{0,15}/ }
      patch ":id", action: :update, constraints: { id: /[1-9][0-9]{0,15}/ }
    end
  end
  scope "core/v1/admin", controller: "core/admin", defaults: { format: :json } do
    get "accounts", action: :accounts
    post "accounts/:user_id/suspend", action: :suspend_account, constraints: { user_id: /[1-9][0-9]{0,10}/ }
    post "accounts/:user_id/reactivate", action: :reactivate_account, constraints: { user_id: /[1-9][0-9]{0,10}/ }
    get "groups", action: :groups
    post "groups", action: :create_group
    post "groups/:id/members", action: :add_group_member, constraints: { id: /[1-9][0-9]{0,18}/ }
    delete "groups/:id/members/:user_id", action: :remove_group_member,
      constraints: { id: /[1-9][0-9]{0,18}/, user_id: /[1-9][0-9]{0,10}/ }
  end
  scope "core/v1", controller: "core/registry", defaults: { format: :json } do
    get "capabilities", action: :capabilities
    get "readiness", action: :readiness
    get "me/analysis-profile", action: :analysis_profile
    post "me/analysis-profile", action: :update_analysis_profile
    get "me/search-profile", action: :search_profile
    post "me/search-profile", action: :update_search_profile
    get "principals", action: :principals
    get "resources", action: :index
    post "resources", action: :create
    get "resources/:id", action: :show, constraints: { id: /[1-9][0-9]{0,18}/ }
    patch "resources/:id", action: :update, constraints: { id: /[1-9][0-9]{0,18}/ }
    get "resources/:id/resolution", action: :resolve, constraints: { id: /[1-9][0-9]{0,18}/ }
    get "resources/:id/snapshot", action: :snapshot, constraints: { id: /[1-9][0-9]{0,18}/ }
    get "resources/:id/impact", action: :impact, constraints: { id: /[1-9][0-9]{0,15}/ }
    get "resources/:id/dependencies", action: :dependencies, constraints: { id: /[1-9][0-9]{0,18}/ }
    get "resources/:id/revisions", action: :history, constraints: { id: /[1-9][0-9]{0,18}/ }
    get "resources/:id/revisions/:revision_id", action: :revision,
      constraints: { id: /[1-9][0-9]{0,18}/, revision_id: /[1-9][0-9]{0,18}/ }
    post "resources/:id/revisions", action: :revise, constraints: { id: /[1-9][0-9]{0,18}/ }
    post "resources/:id/activation", action: :activate, constraints: { id: /[1-9][0-9]{0,18}/ }
    post "resources/:id/pause-state", action: :pause_state, constraints: { id: /[1-9][0-9]{0,18}/ }
    post "resources/:id/archive", action: :archive, constraints: { id: /[1-9][0-9]{0,18}/ }
    get "resources/:id/permissions", action: :permissions, constraints: { id: /[1-9][0-9]{0,18}/ }
    get "resources/:id/effective-permissions", action: :effective_permissions, constraints: { id: /[1-9][0-9]{0,18}/ }
    patch "resources/:id/permissions", action: :update_permissions, constraints: { id: /[1-9][0-9]{0,18}/ }
  end

  scope "core/manage", controller: "core/management", defaults: { format: :html } do
    get "/" => :index, as: :core_manage
    post "/" => :create
    get "new" => :new, as: :core_manage_new
    get "accounts" => :accounts, as: :core_manage_accounts
    get "groups" => :groups, as: :core_manage_groups
    get "ingestions" => :ingestions, as: :core_manage_ingestions
    scope "resources/:id", constraints: { id: /[1-9][0-9]{0,18}/ } do
      get "/" => :show, as: :core_manage_resource
      post "revisions" => :revise, as: :core_manage_revise
      post "activation" => :activate, as: :core_manage_activate
    end
  end

  # Admin
  get "admin" => "admin#index"
  get "admin/index" => "admin#index" # FIXME: remove this
  match "admin/edit_user", via: [ :post, :get ]
  match "admin/reset_password", via: [ :post, :get ]

  # Advertisements
  resources :advertisements do
    collection do
      post :update_multiple
    end
    member do
      get :redirect
    end
  end

  # Artist
  match "artist(.:format)" => "artist#index", :via => [ :post, :get ]
  match "artist/index(.:format)" => "artist#index", :via => [ :post, :get ] # FIXME: remove this
  match "artist/create(.:format)", via: [ :post, :get ]
  match "artist/destroy(.:format)(/:id)" => "artist#destroy", :via => [ :post, :get ]
  match "artist/preview", via: [ :post, :get ]
  match "artist/show(/:id)" => "artist#show", :via => [ :post, :get ]
  match "artist/update(.:format)(/:id)" => "artist#update", :via => [ :post, :get ]

  # Banned
  match "banned" => "banned#index", :via => [ :post, :get ]
  match "banned/index" => "banned#index", :via => [ :post, :get ] # FIXME: remove this

  # Batch
  match "batch" => "batch#index", :via => [ :post, :get ]
  match "batch/index" => "batch#index", :via => [ :post, :get ] # FIXME: remove this
  match "batch/create", via: [ :post, :get ]
  post "batch/enqueue"
  post "batch/update"

  # Blocks
  post "blocks/block_ip"
  post "blocks/unblock_ip"

  # Comment
  match "comment" => "comment#index", :via => [ :post, :get ]
  match "comment/index" => "comment#index", :via => [ :post, :get ] # FIXME: remove this
  match "comment/edit(/:id)" => "comment#edit", :via => [ :post, :get ]
  match "comment/moderate", via: [ :post, :get ]
  match "comment/search", via: [ :post, :get ]
  match "comment/show(.:format)(/:id)" => "comment#show", :via => [ :post, :get ]
  match "comment/destroy(.:format)(/:id)" => "comment#destroy", :via => [ :post, :delete ]
  match "comment/update(/:id)" => "comment#update", :via => [ :post, :put ]
  post "comment/create(.:format)"
  post "comment/mark_as_spam(/:id)" => "comment#mark_as_spam"

  # Dmail
  match "dmail(/inbox)" => "dmail#inbox", :via => [ :post, :get ]
  match "dmail/compose", via: [ :post, :get ]
  get "dmail/preview"
  match "dmail/show(/:id)" => "dmail#show", :via => [ :post, :get ]
  match "dmail/show_previous_messages", via: [ :post, :get ]
  post "dmail/create"
  get "dmail/mark_all_read" => "dmail#confirm_mark_all_read"
  post "dmail/mark_all_read"

  # Favorite
  match "favorite/list_users(.:format)", via: [ :post, :get ]

  # Forum
  match "forum(.:format)" => "forum#index", :via => [ :post, :get ]
  match "forum/index(.:format)" => "forum#index", :via => [ :post, :get ] # FIXME: remove this
  match "forum/preview", via: [ :post, :get ]
  match "forum/new", via: [ :post, :get ]
  match "forum/add", via: [ :post, :get ]
  match "forum/edit(/:id)" => "forum#edit", :via => [ :post, :get ]
  match "forum/show(/:id)" => "forum#show", :via => [ :post, :get ]
  match "forum/search", via: [ :post, :get ]
  match "forum/mark_all_read", via: [ :post, :get ]
  match "forum/lock", via: [ :post, :put ]
  match "forum/stick(/:id)" => "forum#stick", :via => [ :post, :put ]
  match "forum/unlock(/:id)" => "forum#unlock", :via => [ :post, :put ]
  match "forum/unstick(/:id)" => "forum#unstick", :via => [ :post, :put ]
  match "forum/update(/:id)" => "forum#update", :via => [ :post, :put ]
  match "forum/destroy(/:id)" => "forum#destroy", :via => [ :post, :delete ]
  post "forum/create"

  # Help
  get "help(/:page)" => "help#show", :as => "help"

  # History
  match "history" => "history#index", :via => [ :post, :get ]
  match "history/index" => "history#index", :via => [ :post, :get ] # FIXME: remove this
  post "history/undo"

  # Inline
  match "inline" => "inline#index", :via => [ :post, :get ]
  match "inline/index" => "inline#index", :via => [ :post, :get ] # FIXME: remove this
  match "inline/add_image(/:id)" => "inline#add_image", :via => [ :post, :get ]
  post "inline/create"
  match "inline/crop(/:id)" => "inline#crop", :via => [ :post, :get ]
  match "inline/edit(/:id)" => "inline#edit", :via => [ :post, :get ]
  match "inline/copy(/:id)" => "inline#copy", :via => [ :post, :put ]
  match "inline/update(/:id)" => "inline#update", :via => [ :post, :put ]
  match "inline/delete(/:id)" => "inline#delete", :via => [ :post, :delete ]
  match "inline/delete_image(/:id)" => "inline#delete_image", :via => [ :post, :delete ]

  # JobTask
  match "job_task" => "job_task#index", :via => [ :post, :get ]
  match "job_task/index" => "job_task#index", :via => [ :post, :get ] # FIXME: remove this
  match "job_task/destroy(/:id)" => "job_task#destroy", :via => [ :post, :get ]
  match "job_task/restart(/:id)" => "job_task#restart", :via => [ :post, :get ]
  match "job_task/show(/:id)" => "job_task#show", :via => [ :post, :get ]

  # Note
  match "note(.:format)" => "note#index", :via => [ :post, :get ]
  match "note/index(.:format)" => "note#index", :via => [ :post, :get ] # FIXME: remove this
  match "note/history(.:format)(/:id)" => "note#history", :via => [ :post, :get ]
  match "note/search(.:format)", via: [ :post, :get ]
  match "note/revert(.:format)(/:id)" => "note#revert", :via => [ :post, :put ]
  match "note/update(.:format)(/:id)" => "note#update", :via => [ :post, :put ]

  # Pool
  match "pool(.:format)" => "pool#index", :via => [ :post, :get ]
  match "pool/index(.:format)" => "pool#index", :via => [ :post, :get ] # FIXME: remove this
  match "pool/add_post(.:format)" => "pool#add_post", :via => [ :post, :get ]
  match "pool/copy(/:id)" => "pool#copy", :via => [ :post, :get ]
  match "pool/create(.:format)" => "pool#create", :via => [ :post, :get ]
  match "pool/destroy(.:format)(/:id)" => "pool#destroy", :via => [ :post, :get ]
  match "pool/import(/:id)" => "pool#import", :via => [ :post, :get ]
  match "pool/order(/:id)" => "pool#order", :via => [ :post, :get ]
  match "pool/remove_post(.:format)" => "pool#remove_post", :via => [ :post, :get ]
  match "pool/select", via: [ :post, :get ]
  match "pool/show(.:format)(/:id)" => "pool#show", :via => [ :post, :get ]
  match "pool/transfer_metadata", via: [ :post, :get ]
  match "pool/update(.:format)(/:id)" => "pool#update", :via => [ :post, :get ]
  get "pool/zip/:id" => "pool#zip"

  # Post
  get "post(.:format)" => "post#index"
  get "post/index(.:format)" => "post#index" # FIXME: remove this
  post "post/acknowledge_new_deleted_posts"
  post "post/activate"
  get "post/atom(.:format)" => "post#atom", :defaults => { format: :atom }
  get "post/browse"
  match "post/delete(/:id)" => "post#delete", :via => [ :post, :get ]
  match "post/deleted_index", via: [ :post, :get ]
  get "post/error"
  match "post/moderate", via: [ :post, :get ]
  get "post/piclens", defaults: { format: :rss }
  match "post/popular_by_day", via: [ :post, :get ]
  match "post/popular_by_month", via: [ :post, :get ]
  match "post/popular_by_week", via: [ :post, :get ]
  match "post/popular_recent", via: [ :post, :get ]
  match "post/random(/:id)" => "post#random", :via => [ :post, :get ]
  get "post/show(/:id)(/*tag_title)" => "post#show", :constraints => { id: /\d+/ }, :format => false
  match "post/similar(/:id)" => "post#similar", :via => [ :post, :get ]
  post "post/undelete(/:id)" => "post#undelete"
  post "post/update_batch"
  match "post/upload", via: [ :post, :get ]
  match "post/upload_problem", via: [ :post, :get ]
  match "post/view(/:id)" => "post#view", :via => [ :post, :get ]
  match "post/flag(/:id)" => "post#flag", :via => [ :post, :put ]
  match "post/revert_tags(.:format)(/:id)" => "post#revert_tags", :via => [ :post, :put ]
  match "post/update(.:format)(/:id)" => "post#update", :via => [ :post, :put ]
  match "post/vote(.:format)(/:id)" => "post#vote", :via => [ :post, :put ]
  match "post/destroy(.:format)(/:id)" => "post#destroy", :via => [ :post, :delete ]
  post "post/create(.:format)" => "post#create"

  match "atom" => "post#atom", :defaults => { format: :atom }, :via => [ :post, :get ]

  # Report
  match "report/tag_updates", via: [ :post, :get ]
  match "report/note_updates", via: [ :post, :get ]
  match "report/wiki_updates", via: [ :post, :get ]
  match "report/post_uploads", via: [ :post, :get ]
  match "report/votes", via: [ :post, :get ]
  match "report/set_dates", via: [ :post, :get ]

  # Settings
  namespace :settings do
    resource :api, only: [ :show, :update ]
  end

  # Static
  match "static/500", via: [ :post, :get ]
  match "static/more", via: [ :post, :get ]
  match "static/terms_of_service", via: [ :post, :get ]
  match "/opensearch" => "static#opensearch", :via => [ :post, :get ]

  # TagAlias
  match "tag_alias" => "tag_alias#index", :via => [ :post, :get ]
  match "tag_alias/index" => "tag_alias#index", :via => [ :post, :get ] # FIXME: remove this
  match "tag_alias/update", via: [ :post, :put ]
  post "tag_alias/create"

  # Tag
  match "tag(.:format)" => "tag#index", :via => [ :post, :get ]
  match "tag/index(.:format)" => "tag#index", :via => [ :post, :get ] # FIXME: remove this
  get "tag/autocomplete_name", as: :ac_tag_name
  match "tag/cloud", via: [ :post, :get ]
  match "tag/edit(/:id)" => "tag#edit", :via => [ :post, :get ]
  match "tag/edit_preview", via: [ :post, :get ]
  match "tag/mass_edit", via: [ :post, :get ]
  match "tag/popular_by_day", via: [ :post, :get ]
  match "tag/popular_by_month", via: [ :post, :get ]
  match "tag/popular_by_week", via: [ :post, :get ]
  match "tag/related(.:format)" => "tag#related", :via => [ :post, :get ]
  match "tag/show(/:id)" => "tag#show", :via => [ :post, :get ]
  get "tag/summary"
  post "tag/update(.:format)" => "tag#update"

  # TagImplication
  match "tag_implication" => "tag_implication#index", :via => [ :post, :get ]
  match "tag_implication/index" => "tag_implication#index", :via => [ :post, :get ] # FIXME: remove this
  match "tag_implication/update", via: [ :post, :put ]
  post "tag_implication/create"

  # TagSubscription
  match "tag_subscription" => "tag_subscription#index", :via => [ :post, :get ]
  match "tag_subscription/index" => "tag_subscription#index", :via => [ :post, :get ] # FIXME: remove this
  match "tag_subscription/create", via: [ :post, :get ]
  match "tag_subscription/update", via: [ :post, :get ]
  match "tag_subscription/destroy(/:id)" => "tag_subscription#destroy", :via => [ :post, :get ]

  # User
  get "user/autocomplete_name", as: :ac_user_name
  match "user(.:format)" => "user#index", :via => [ :post, :get ]
  match "user/index(.:format)" => "user#index", :via => [ :post, :get ] # FIXME: remove this
  match "user/activate_user", via: [ :post, :get ]
  match "user/block(/:id)" => "user#block", :via => [ :post, :get ]
  match "user/change_email", via: [ :post, :get ]
  match "user/change_password", via: [ :post, :get ]
  post "user/check"
  match "user/edit", via: [ :post, :get ]
  match "user/home", via: [ :post, :get ]
  match "user/invites", via: [ :post, :get ]
  match "user/login", via: [ :post, :get ]
  match "user/remove_from_blacklist", via: [ :post, :get ]
  match "user/resend_confirmation", via: [ :post, :get ]
  match "user/reset_password", via: [ :post, :get ]
  match "user/set_avatar(/:id)" => "user#set_avatar", :via => [ :post, :get ]
  match "user/show(/:id)" => "user#show", :via => [ :post, :get ]
  match "user/show_blocked_users", via: [ :post, :get ]
  match "user/signup", via: [ :post, :get ]
  post "user/unblock"
  match "user/authenticate", via: [ :post, :put ]
  match "user/modify_blacklist", via: [ :post, :put ]
  match "user/update", via: [ :post, :put, :patch ]
  post "user/create"
  post "user/remove_avatar/:id" => "user#remove_avatar"

  # Session, but in user for now
  delete "session", to: "user#logout", as: :logout

  # UserRecord
  match "user_record" => "user_record#index", :via => [ :post, :get ]
  match "user_record/index" => "user_record#index", :via => [ :post, :get ] # FIXME: remove this
  match "user_record/create(/:id)" => "user_record#create", :via => [ :post, :get ]
  match "user_record/destroy(/:id)" => "user_record#destroy", :via => [ :post, :delete ]

  # Wiki
  match "wiki(.:format)" => "wiki#index", :via => [ :post, :get ]
  match "wiki/index(.:format)" => "wiki#index", :via => [ :post, :get ] # FIXME: remove this
  match "wiki/add", via: [ :post, :get ]
  match "wiki/diff", via: [ :post, :get ]
  match "wiki/edit", via: [ :post, :get ]
  match "wiki/history(.:format)(/:id)" => "wiki#history", :via => [ :post, :get ]
  match "wiki/preview", via: [ :post, :get ]
  match "wiki/recent_changes", via: [ :post, :get ]
  match "wiki/rename", via: [ :post, :get ]
  get "wiki/show(.:format)" => "wiki#show"
  match "wiki/lock(.:format)" => "wiki#lock", :via => [ :post, :put ]
  match "wiki/revert(.:format)" => "wiki#revert", :via => [ :post, :put ]
  match "wiki/unlock(.:format)" => "wiki#unlock", :via => [ :post, :put ]
  match "wiki/update(.:format)" => "wiki#update", :via => [ :post, :put ]
  match "wiki/destroy(.:format)" => "wiki#destroy", :via => [ :post, :delete ]
  post "wiki/create(.:format)" => "wiki#create"

  get "data/:variant/:a/:b/:digest.:format" => "core/ingestion#show",
    constraints: { variant: /image|preview/, a: /[0-9a-f]{2}/, b: /[0-9a-f]{2}/,
      digest: /[0-9a-f]{32}/, format: /jpg|png|gif|webp/ }

  root to: "static#index"

  get "errors/not_found" if Rails.env.development?
  match "*path" => "errors#not_found", :via => [ :get, :post ] unless Rails.env.development?
end
