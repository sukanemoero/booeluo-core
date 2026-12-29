module Core
  class ExecutionController < ActionController::API
    wrap_parameters false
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
    rescue_from NativeExecutionMedia::Conflict do
      problem("native_media_conflict", :conflict)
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

      allow_historical = false
      if request.raw_post.to_s.present?
        raise Registry::Invalid unless request.media_type == "application/json"
        body = request.request_parameters
        raise Registry::Invalid unless body.keys == ["mode"] && body["mode"] == "historical_retry"
        allow_historical = true
      end

      peer_cert = request.env["puma.peercert"]
      render json: ExecutionGrant.redeem!(
        authorization.delete_prefix("Bearer "),
        peer_cert: peer_cert,
        allow_historical: allow_historical
      )
    end

    # Internal, workload-authenticated diagnostics, not a delegation endpoint.
    # Do not allow the BFF/browser to retrieve unredacted transport references.
    def runtime_context
      NativeExecutionMedia.peer!(request.env["puma.peercert"])
      authorization = request.authorization
      raise Oidc::Error unless authorization&.match?(/\ABearer [^ ]{1,8192}\z/)
      raise Registry::Invalid unless request.query_parameters.empty? &&
        request.raw_post.to_s.empty?
      claims = Oidc.new.access_token(authorization.delete_prefix("Bearer "), scope: "core.registry.use")
      actor = Identity.user_for(claims)
      authenticated = Identity.verified(claims)
      raise ActiveRecord::RecordNotFound unless actor&.is_member_or_higher?
      ids = %i[resource_id revision_id].map do |key|
        raw = params[key]
        raise ActiveRecord::RecordNotFound unless raw.is_a?(String) &&
          raw.match?(/\A[1-9][0-9]{0,18}\z/) && raw.to_i < 2**63
        raw.to_i
      end
      resource_id, revision_id = ids
      raise ActiveRecord::RecordNotFound unless Resource.permitted(actor, "view", authenticated: authenticated).exists?(id: resource_id)
      graph = Snapshot.new(actor, authenticated: authenticated).active!(resource_id)
      return problem("revision_changed", :conflict) unless graph.first.id == revision_id
      render json: ExecutionGrant.runtime_context(graph)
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
        job_id: body["job_id"],
        issued_at: body["issued_at"]
      )
      if body.key?("native_source") || body.key?("secondary_native_source") || NativeExecutionMedia.bound?(body["job_id"])
        native = result.fetch(:authorized) && NativeExecutionMedia.authorized?(
          job_id: body["job_id"], snapshot_id: body["native_snapshot_id"],
          source: body["native_source"], secondary_source: body["secondary_native_source"],
          subject_issuer: body["subject_issuer"],
          subject_id: body["subject_id"], revision_ids: body["revision_ids"],
          peer_cert: request.env["puma.peercert"])
        result = result.merge(authorized: native, native_source_authorized: native,
          reason: native ? "ok" : "native_media_revoked_or_mismatched")
      end
      render json: result, status: :ok
    end

    def bind_media
      authorization = request.authorization
      raise Oidc::Error unless authorization&.match?(/\ABearer [^ ]{1,8192}\z/)
      return problem("invalid_request", :unprocessable_entity) unless request.media_type == "application/json"

      claims = Oidc.new.access_token(authorization.delete_prefix("Bearer "), scope: "core.library.read")
      body = request.request_parameters
      allowed_keys = body.keys.sort
      unless allowed_keys == %w[snapshot_id source] || allowed_keys == %w[secondary_source snapshot_id source]
        return problem("invalid_request", :unprocessable_entity)
      end
      binding, slot = NativeExecutionMedia.bind!(
        job_id: params[:job_id], snapshot_id: body["snapshot_id"],
        source: body["source"], secondary_source: body["secondary_source"],
        claims: claims, peer_cert: request.env["puma.peercert"]
      )
      payload = { job_id: binding.job_id, snapshot_id: binding.snapshot_id, source: binding.source,
        native_source_authorized: true }
      payload[:secondary_source] = slot.source if slot
      render json: payload
    end

    def original_media
      slot = params[:slot].presence || "primary"
      source, bytes = NativeExecutionMedia.original!(job_id: params[:job_id], peer_cert: request.env["puma.peercert"], slot: slot)
      response.headers["Content-Security-Policy"] = "default-src 'none'; sandbox"
      response.headers["X-Content-Type-Options"] = "nosniff"
      response.headers["X-Booeluo-SHA256"] = source.fetch("sha256")
      response.headers["X-Booeluo-Post-Id"] = source.fetch("post_id").to_s
      response.headers["X-Booeluo-Ingestion-Id"] = source.fetch("ingestion_id")
      response.headers["ETag"] = %("sha256:#{source.fetch('sha256')}")
      send_data bytes, disposition: "attachment", type: source.fetch("content_type"), filename: "original"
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
