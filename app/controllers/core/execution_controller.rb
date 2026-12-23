module Core
  class ExecutionController < ActionController::API
    before_action { response.headers["Cache-Control"] = "no-store" }
    rescue_from Oidc::Error, HttpsJson::Error do
      response.headers["WWW-Authenticate"] = "Bearer"
      problem("authentication_required", :unauthorized)
    end
    rescue_from ActiveRecord::RecordNotFound do
      problem("not_found", :not_found)
    end
    rescue_from ExecutionGrant::Unavailable do
      problem("execution_delegation_unavailable", :service_unavailable)
    end
    rescue_from ExecutionGrant::Replayed do
      problem("execution_grant_consumed", :conflict)
    end
    rescue_from Registry::Invalid do
      problem("invalid_configuration", :unprocessable_entity)
    end

    def create
      authorization = request.authorization
      raise Oidc::Error unless authorization&.match?(/\ABearer [^ ]{1,8192}\z/)

      peer_cert = request.env["puma.peercert"]
      render json: ExecutionGrant.redeem!(authorization.delete_prefix("Bearer "), peer_cert: peer_cert)
    end

    private

    def problem(code, status)
      render json: { error: { code: code } }, status: status
    end
  end
end
