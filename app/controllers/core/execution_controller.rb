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

    def check_authorization
      verify_workload_peer!
      return if performed?

      unless request.media_type == "application/json"
        return problem("invalid_request", :unprocessable_entity)
      end

      body = request.request_parameters
      result = ExecutionGrant.authorize_pinned!(
        subject_issuer: body["subject_issuer"],
        subject_id: body["subject_id"],
        revision_ids: body["revision_ids"],
        job_id: body["job_id"]
      )
      render json: result, status: :ok
    end

    def authz_events
      verify_workload_peer!
      return if performed?

      after_id = params.fetch(:after, "0").to_i
      after_id = 0 if after_id < 0
      limit = [[params.fetch(:limit, "100").to_i, 1].max, 200].min
      rows = AuthzOutboxEvent.where("id > ?", after_id).order(:id).limit(limit + 1).to_a
      page = rows.first(limit)
      items = page.map do |ev|
        {
          id: ev.id,
          event_type: ev.event_type,
          resource_id: ev.resource_id,
          user_id: ev.user_id,
          group_id: ev.group_id,
          generation: ev.generation,
          occurred_at: ev.occurred_at.utc.iso8601
        }
      end
      render json: { items: items, next: (page.last.id.to_s if rows.length > limit) }
    end

    private

    def verify_workload_peer!
      return unless ExecutionGrant.require_peer_san?

      peer_cert = request.env["puma.peercert"]
      sans = ExecutionGrant.peer_uri_sans(peer_cert)
      allowed = ExecutionGrant.allowed_act_subs
      unless sans.length == 1 && allowed.include?(sans.first)
        problem("forbidden", :forbidden)
      end
    end

    def problem(code, status)
      render json: { error: { code: code } }, status: status
    end
  end
end
