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

    def self.redeem!(token)
      raise Unavailable unless configured?

      claims = Oidc.new.execution_token(token, scope: SCOPE)
      resource_id, revision_id, job_id = claims.values_at("core_resource_id", "core_revision_id", "core_job_id")
      unless [resource_id, revision_id].all? { |id| id.is_a?(Integer) && id.between?(1, 2**63 - 1) } &&
          job_id.is_a?(String) && job_id.match?(/\A[a-zA-Z0-9_.:-]{1,128}\z/) &&
          (1..LIFETIME).cover?(claims.fetch("exp") - claims.fetch("iat"))
        raise Oidc::Error, "invalid execution grant"
      end

      actor = Identity.user_for(claims)
      raise ActiveRecord::RecordNotFound unless actor&.is_member_or_higher?

      ExecutionRedemption.transaction do
        graph = Snapshot.new(actor, authenticated: Identity.verified(claims)).active!(resource_id)
        unless graph.first.id == revision_id && graph.first.kind == "strategy"
          raise ActiveRecord::RecordNotFound
        end

        payload = execution_payload(graph, job_id)
        now = Time.current
        expires = Time.at(claims.fetch("exp"))
        raise Oidc::Error, "expired execution grant" unless expires > now

        digest = Digest::SHA256.hexdigest(JSON.generate(claims.values_at("iss", "client_id", "jti")))
        ExecutionRedemption.create!(token_digest: digest, actor_id: actor.id, resource_id: resource_id,
          revision_id: revision_id, expires_at: expires, created_at: now)
        payload
      end
    rescue ActiveRecord::RecordNotUnique
      raise Replayed
    end

    def self.execution_payload(graph, job_id)
      root = graph.first
      revisions = graph.uniq(&:id).sort_by(&:id).map do |revision|
        settings = RegistryConfig.validate!(revision.kind, revision.settings)
        { id: revision.id, resource_id: revision.resource_id, kind: revision.kind,
          settings: settings, dependency_id: revision.dependency_id, bindings: Snapshot.bindings(revision) }
      end
      profile = revisions.find { |revision| revision.fetch(:id) == root.dependency_id }
      by_id = revisions.index_by { |revision| revision.fetch(:id) }
      effective_bindings = profile.fetch(:bindings).map do |binding|
        model = by_id.fetch(binding.fetch("model_revision_id"))
        parameters = model.fetch(:settings).slice("max_output_tokens")
          .merge(profile.fetch(:settings).fetch("overrides", {})).merge(binding.fetch("overrides", {}))
        binding.merge("effective_parameters" => parameters)
      end
      document = { schema_version: 1, strategy_resource_id: root.resource_id, strategy_revision_id: root.id,
        effective_bindings: effective_bindings,
        precedence: ["connection_transport", "model_parameters", "profile_overrides", "binding_overrides"],
        revisions: revisions }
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
    private_class_method :execution_payload, :canonical
  end
end
