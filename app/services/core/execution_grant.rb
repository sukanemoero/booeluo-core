module Core
  class ExecutionGrant
    class Unavailable < StandardError; end
    class Replayed < StandardError; end
    SCOPE = "core.registry.execute"
    LIFETIME = 60

    def self.configured?
      audience = ENV["CORE_OIDC_EXECUTION_AUDIENCE"].presence
      Oidc.configured? && audience.present? &&
        ![ENV["CORE_OIDC_CLIENT_ID"], ENV["CORE_OIDC_API_AUDIENCE"]].include?(audience) &&
        ENV["CORE_OIDC_EXECUTION_CLIENTS"].present?
    end

    DEFAULT_ALLOWED_ACT_SUBS = ["spiffe://security.example.internal/workload/backend"].freeze

    def self.allowed_act_subs
      configured = ENV["CORE_EXECUTION_ALLOWED_ACT_SUBS"].to_s.split
      configured.empty? ? DEFAULT_ALLOWED_ACT_SUBS : configured
    end

    def self.require_peer_san?
      return ENV["CORE_EXECUTION_REQUIRE_PEER_SAN"] == "1" if ENV.key?("CORE_EXECUTION_REQUIRE_PEER_SAN")

      ENV["CORE_RUNTIME_STRICT"] == "1"
    end

    def self.peer_uri_sans(cert)
      return [] unless cert.is_a?(OpenSSL::X509::Certificate)

      ext = cert.extensions.find { |e| e.oid == "subjectAltName" }
      return [] unless ext

      ext.value.split(",").map(&:strip).filter_map do |entry|
        entry.delete_prefix("URI:") if entry.start_with?("URI:")
      end
    end

    def self.redeem!(token, peer_cert: nil, allow_historical: false)
      raise Unavailable unless configured?

      claims = Oidc.new.execution_token(token, scope: SCOPE)
      resource_id, revision_id, job_id = claims.values_at("core_resource_id", "core_revision_id", "core_job_id")
      act_sub = claims["act"].is_a?(Hash) ? claims["act"]["sub"] : nil
      allowed_subs = allowed_act_subs
      unless [resource_id, revision_id].all? { |id| id.is_a?(Integer) && id.between?(1, 2**63 - 1) } &&
          job_id.is_a?(String) && job_id.match?(/\A[a-zA-Z0-9_.:-]{1,128}\z/) &&
          act_sub.is_a?(String) && allowed_subs.include?(act_sub) &&
          (ENV["CORE_EXECUTION_REQUIRE_AAL2"] == "0" || claims["acr"] == "aal2") &&
          (1..LIFETIME).cover?(claims.fetch("exp") - claims.fetch("iat"))
        raise Oidc::Error, "invalid execution grant"
      end

      if require_peer_san?
        sans = peer_uri_sans(peer_cert)
        raise Oidc::Error, "missing or mismatched peer SPIFFE SAN" unless sans.length == 1 && allowed_subs.include?(sans.first) && sans.first == act_sub
      end

      actor = Identity.user_for(claims)
      raise ActiveRecord::RecordNotFound unless actor&.is_member_or_higher?

      ExecutionRedemption.transaction do
        snapshot = Snapshot.new(actor, authenticated: Identity.verified(claims))
        graph = if allow_historical
          nodes = snapshot.use!([revision_id], lock: true)
          raise ActiveRecord::RecordNotFound unless nodes.first.resource_id == resource_id
          nodes
        else
          snapshot.active!(resource_id, lock: true)
        end
        unless graph.first.id == revision_id && %w[profile strategy].include?(graph.first.kind)
          raise ActiveRecord::RecordNotFound
        end

        payload = execution_payload(graph, job_id)
        now = Time.current
        expires = Time.at(claims.fetch("exp"))
        raise Oidc::Error, "expired execution grant" unless expires > now

        digest = Digest::SHA256.hexdigest(JSON.generate(claims.values_at("iss", "client_id", "jti")))
        ExecutionRedemption.create!(token_digest: digest, actor_id: actor.id, resource_id: resource_id,
          revision_id: revision_id, expires_at: expires, created_at: now, grant_issued_at: claims.fetch("iat"),
          job_id: job_id, snapshot_id: payload.fetch(:snapshot_id), subject_issuer: claims.fetch("iss"),
          subject_id: claims.fetch("sub"), workload_identity: act_sub,
          revision_ids: payload.fetch(:revisions).map { |entry| entry.fetch(:id) }.sort)
        payload
      end
    rescue ActiveRecord::RecordNotUnique
      raise Replayed
    end

    def self.authorize_pinned!(subject_issuer:, subject_id:, revision_ids:, job_id:, issued_at: nil)
      checked_at = Time.current.utc.iso8601
      epoch = AuthzOutboxEvent.maximum(:id) || 0
      unless subject_issuer.is_a?(String) && subject_id.is_a?(String) &&
          job_id.is_a?(String) && revision_ids.is_a?(Array) &&
          revision_ids.any? && revision_ids.length <= Snapshot::MAX_REVISIONS &&
          revision_ids.all? { |id| id.is_a?(Integer) && id > 0 }
        return { authorized: false, reason: "invalid_request", checked_at: checked_at, authz_epoch: epoch }
      end

      identity = Identity.linked.find_by(issuer: subject_issuer, subject: subject_id)
      return { authorized: false, reason: "identity_revoked_or_missing", checked_at: checked_at, authz_epoch: epoch } unless identity

      account = Account.find_by(user_id: identity.user_id)
      return { authorized: false, reason: "account_inactive", checked_at: checked_at, authz_epoch: epoch } unless account&.state == "active"
      if issued_at.is_a?(Integer) && account.tokens_not_before && issued_at < account.tokens_not_before
        return { authorized: false, reason: "session_revoked", checked_at: checked_at, authz_epoch: epoch }
      end

      actor = User.find_by(id: identity.user_id)
      return { authorized: false, reason: "user_inactive", checked_at: checked_at, authz_epoch: epoch } unless actor&.is_member_or_higher?

      # Historic pins are allowed even if a newer revision is active; check that
      # every pinned resource is non-archived, actor currently holds 'use', and
      # each pinned revision remains compliant with current registry policy.
      pinned_revisions = Revision.where(id: revision_ids.uniq).to_a
      if pinned_revisions.length != revision_ids.uniq.length
        return { authorized: false, reason: "revision_missing", checked_at: checked_at, authz_epoch: epoch }
      end
      resource_ids = pinned_revisions.map(&:resource_id).uniq

      permitted_ids = Resource.permitted(actor, "use").where(id: resource_ids).pluck(:id)
      unless (resource_ids - permitted_ids).empty?
        return { authorized: false, reason: "permission_revoked", checked_at: checked_at, authz_epoch: epoch }
      end

      begin
        pinned_revisions.each do |rev|
          validated = RegistryConfig.validate!(rev.kind, rev.settings)
          if rev.kind == "connection" && validated["enabled"] == false
            return { authorized: false, reason: "connection_disabled", checked_at: checked_at, authz_epoch: epoch }
          end
        end
      rescue Registry::Invalid
        return { authorized: false, reason: "policy_invalid", checked_at: checked_at, authz_epoch: epoch }
      end

      { authorized: true, reason: "ok", checked_at: checked_at, authz_epoch: epoch }
    end

    # Internal diagnostics use the same immutable revision and parameter
    # projection, but cannot create a receipt, grant or send-capable snapshot.
    def self.runtime_context(graph)
      root = graph.first
      revisions = registry_revisions(graph, require_pin: false)
      bindings = %w[profile strategy].include?(root.kind) ? effective_bindings_for(root, revisions) : []
      { schema_version: 1, resource_id: root.resource_id, revision_id: root.id,
        kind: root.kind, revisions: revisions, effective_bindings: bindings }
    end

    def self.registry_revisions(graph, require_pin: true)
      graph.uniq(&:id).sort_by(&:id).map do |revision|
        settings = RegistryConfig.validate!(revision.kind, revision.settings).dup
        entry = { id: revision.id, resource_id: revision.resource_id, kind: revision.kind,
          settings: settings, dependency_id: revision.dependency_id, bindings: Snapshot.bindings(revision) }
        if revision.kind == "connection"
          cred_ver = settings["credential_version"] || revision.try(:credential_version)
          if settings["protocol"] != "http-json" && settings["credential_ref"].present?
            if cred_ver.nil? || cred_ver.to_i < 1
              raise Registry::Invalid, "missing pinned credential_version" if require_pin
            else
              cred_ver = cred_ver.to_i
              settings["credential_version"] = cred_ver
              entry[:credential_version] = cred_ver
            end
          elsif cred_ver
            cred_ver = cred_ver.to_i
            settings["credential_version"] = cred_ver
            entry[:credential_version] = cred_ver
          end
        end
        entry
      end
    end

    def self.effective_bindings_for(root, revisions)
      profile_id = root.kind == "profile" ? root.id : root.dependency_id
      profile = revisions.find { |revision| revision.fetch(:id) == profile_id && revision.fetch(:kind) == "profile" }
      raise Registry::Invalid, "missing execution profile" unless profile
      by_id = revisions.index_by { |revision| revision.fetch(:id) }
      profile.fetch(:bindings).map do |binding|
        model = by_id.fetch(binding.fetch("model_revision_id"))
        model_settings = model.fetch(:settings)
        # Precedence: model max_output_tokens ceiling -> model default_params -> profile overrides -> binding overrides
        model_defaults = model_settings.slice("max_output_tokens")
        if model_settings["default_params"].is_a?(Hash)
          model_defaults = model_defaults.merge(model_settings["default_params"])
        end
        binding_overrides = binding.fetch("overrides", {})
        parameters = model_defaults
          .merge(profile.fetch(:settings).fetch("overrides", {}))
          .merge(binding_overrides.slice("temperature", "top_p", "max_output_tokens"))
        projected = binding.merge("effective_parameters" => parameters)
        if binding_overrides["routing"].is_a?(Hash)
          projected["effective_routing"] = binding_overrides["routing"]
        end
        projected
      end
    end

    def self.execution_payload(graph, job_id)
      root = graph.first
      revisions = registry_revisions(graph)
      effective_bindings = effective_bindings_for(root, revisions)
      # Keep the historical strategy wire representation (and fingerprint)
      # unchanged. A direct profile uses explicit, versioned root identity.
      identity = if root.kind == "profile"
        { schema_version: 2, root_kind: "profile", root_resource_id: root.resource_id, root_revision_id: root.id }
      else
        { schema_version: 1, strategy_resource_id: root.resource_id, strategy_revision_id: root.id }
      end
      document = identity.merge(
        effective_bindings: effective_bindings,
        precedence: ["connection_transport", "model_parameters", "profile_overrides", "binding_overrides"],
        revisions: revisions)
      id = Digest::SHA256.hexdigest(JSON.generate(canonical(document)))
      document.merge(snapshot_id: "sha256:#{id}", job_id: job_id)
    end

    def self.canonical(value)
      case value
      when Hash then value.sort_by { |key, _| key.to_s }.to_h.transform_values { |item| canonical(item) }
      when Array then value.map { |item| canonical(item) }
      else value
      end
    end
    private_class_method :execution_payload, :registry_revisions, :effective_bindings_for, :canonical
  end
end
