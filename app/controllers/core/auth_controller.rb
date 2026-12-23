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

      claims = Oidc.new.finish(flow: flow, state: params[:state],
        code: params[:code], issuer: params[:iss], callback_url: request.base_url + request.path,
        authorization_error: params.key?(:error))

      token = Session.issue_for_identity!(claims, replacing: session[:core_token])
      reset_session
      session[:core_token] = token
      redirect_to user_home_path
    end
  end
end
