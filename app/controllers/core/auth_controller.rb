module Core
  class AuthController < ApplicationController
    rescue_from Oidc::Error, HttpsJson::Error, ActiveRecord::RecordNotFound do
      response.headers["Cache-Control"] = "no-store"
      head :unauthorized
    end

    def start
      response.headers["Cache-Control"] = "no-store"
      url, flow = Oidc.new.start
      session[:core_oidc_flow] = flow
      redirect_to url, allow_other_host: true
    end

    def callback
      response.headers["Cache-Control"] = "no-store"
      response.headers["Referrer-Policy"] = "no-referrer"
      flow = session.delete(:core_oidc_flow)
      raise Oidc::Error, "authorization failed" if params.key?(:error)

      claims = Oidc.new.finish(flow: flow, state: params[:state],
        code: params[:code], issuer: params[:iss], callback_url: request.base_url + request.path)
      user = Identity.user_for(claims)
      raise Oidc::Error, "account is not active" unless user

      Session.for_token(session[:core_token]).delete_all
      reset_session
      session[:core_token] = Session.issue!(user)
      redirect_to user_home_path
    end
  end
end
