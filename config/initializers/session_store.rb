# Be sure to restart your server when you modify this file.

Rails.application.config.session_store :cookie_store,
  key: "__Host-core_#{CONFIG["app_name"].parameterize}",
  secure: true,
  httponly: true,
  same_site: :lax,
  path: "/",
  expire_after: 2.hours
