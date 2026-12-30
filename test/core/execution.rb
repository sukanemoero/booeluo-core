# Run only against the disposable core_acceptance database.
require "minitest/autorun"
require "rack/mock"

class CoreExecutionAcceptance < Minitest::Test
  def setup
    raise "Disposable database required" unless ActiveRecord::Base.connection_db_config.database == "core_acceptance"

    @db = ActiveRecord::Base.connection
    @db.begin_transaction(joinable: false)
    settings = {
      "CORE_ACCOUNT_OPERATOR" => "enabled", "CORE_ACCOUNT_OPERATOR_ROLE" => @db.select_value("SELECT current_user"),
      "CORE_OIDC_ISSUER" => "https://execution-issuer.invalid", "CORE_OIDC_CLIENT_ID" => "core-browser",
      "CORE_OIDC_AUTHORIZATION_URL" => "https://execution-issuer.invalid/authorize",
      "CORE_OIDC_TOKEN_URL" => "https://execution-issuer.invalid/token", "CORE_OIDC_JWKS_URL" => "https://execution-issuer.invalid/jwks",
      "CORE_OIDC_REDIRECT_URI" => "https://core.invalid/core/auth/callback",
      "CORE_OIDC_API_AUDIENCE" => "core-api", "CORE_OIDC_API_CLIENTS" => "gateway",
      "CORE_OIDC_EXECUTION_AUDIENCE" => "core-execution", "CORE_OIDC_EXECUTION_CLIENTS" => "backend-fixture"
    }
    @env_keys = settings.keys
    @previous = ENV.to_h.slice(*@env_keys)
    ENV.update(settings)
    @issuer = settings.fetch("CORE_OIDC_ISSUER")
    operator = Core::AccountOperator.new(operator_ref: "synthetic", evidence_ref: "execution:fixture")
    @owner = operator.provision!(name: "execution_owner", issuer: @issuer, subject: "owner").user
    @other = operator.provision!(name: "execution_other", issuer: @issuer, subject: "other").user
    @registry = Core::Registry.new(@owner)
    _, connection = @registry.create!(name: "Connection", kind: "connection", settings: {
      "protocol" => "https-json", "endpoint" => "https://example.invalid/v1", "credential_ref" => "security:fixture",
      "provider" => "openrouter", "dialect" => "openai_v1", "auth" => "bearer", "capabilities" => ["chat"]
    })
    _, model = @registry.create!(name: "Model", kind: "model", dependency_id: connection.id,
      settings: { "model_code" => "fixture", "display_name" => "Fixture", "capabilities" => ["chat"],
        "modalities" => ["text"], "context_window" => 256, "max_output_tokens" => 128 })
    @profile, profile = @registry.create!(name: "Profile", kind: "profile",
      settings: { "overrides" => { "temperature" => 0.5, "max_output_tokens" => 64 } },
      bindings: [{ "model_revision_id" => model.id, "role" => "primary", "priority" => 0,
        "overrides" => { "max_output_tokens" => 32 } }])
    @profile_revision = profile
    @registry.activate!(@profile.id, generation: 0, revision_id: profile.id)
    @strategy, @revision = @registry.create!(name: "Strategy", kind: "strategy", dependency_id: profile.id,
      settings: { "semantics_version" => 1, "timeout_seconds" => 20, "max_attempts" => 2, "budget_tokens" => 256 })
    @registry.activate!(@strategy.id, generation: 0, revision_id: @revision.id)
    @key = OpenSSL::PKey::RSA.generate(2048)
    @http = Rack::MockRequest.new(Rails.application)
    @request = Core::HttpsJson.method(:request)
    jwk = JWT::JWK.new(@key.public_key, kid: "synthetic")
    Core::Oidc::JWKS_CACHE.clear
    Core::HttpsJson.define_singleton_method(:request) { |_, _| { "keys" => [jwk.export.transform_keys(&:to_s)] } }
  end

  def teardown
    Core::HttpsJson.define_singleton_method(:request, @request) if @request
    Core::Oidc::JWKS_CACHE.clear
    @db.rollback_transaction if @db&.transaction_open?
    @env_keys&.each { |name| ENV.delete(name) }
    ENV.update(@previous || {})
  end

  def test_execution_redeems_exact_strategy_once_without_browser_credentials
    grant = signed
    response = redeem(grant)
    assert_equal 200, response.status
    assert_equal "no-store", response["Cache-Control"]
    document = JSON.parse(response.body)
    assert_equal "job:123", document.fetch("job_id")
    assert_equal @revision.id, document.fetch("strategy_revision_id")
    assert_match(/\Asha256:[0-9a-f]{64}\z/, document.fetch("snapshot_id"))
    assert_equal 32, document.fetch("effective_bindings").first.fetch("effective_parameters").fetch("max_output_tokens")
    assert_equal 0.5, document.fetch("effective_bindings").first.fetch("effective_parameters").fetch("temperature")
    conn_rev = document.fetch("revisions").find { |r| r.fetch("kind") == "connection" }
    owned_ref = conn_rev.fetch("settings").fetch("credential_ref")
    assert_match(/\Asecurity:conn_#{conn_rev.fetch("resource_id")}_[0-9a-f]{24}\z/, owned_ref)
    assert_equal 1, conn_rev.fetch("credential_version")
    assert_equal 1, conn_rev.fetch("settings").fetch("credential_version")
    assert_equal 409, redeem(grant).status
    second = JSON.parse(redeem(signed("jti" => "replacement")).body)
    assert_equal document.fetch("snapshot_id"), second.fetch("snapshot_id")
    ordinary = @http.get("https://core.invalid/core/v1/resources/#{@strategy.id}/snapshot",
      "HTTP_AUTHORIZATION" => "Bearer #{signed("aud" => "core-api", "scope" => "core.registry.use", "client_id" => "gateway")}")
    assert_equal 200, ordinary.status
    refute_includes ordinary.body, owned_ref
    refute_includes ordinary.body, "credential_ref"
    refute_includes ordinary.body, "https://example.invalid"
    refute_includes ordinary.body, "credential_version"
  end

  def test_execution_redeems_direct_profile_without_synthetic_strategy
    claims = { "core_resource_id" => @profile.id, "core_revision_id" => @profile_revision.id }
    grant = signed(claims)
    response = redeem(grant)
    assert_equal 200, response.status
    document = JSON.parse(response.body)
    assert_equal 2, document.fetch("schema_version")
    assert_equal "profile", document.fetch("root_kind")
    assert_equal @profile.id, document.fetch("root_resource_id")
    assert_equal @profile_revision.id, document.fetch("root_revision_id")
    refute document.key?("strategy_resource_id")
    refute document.key?("strategy_revision_id")
    assert_equal %w[connection model profile], document.fetch("revisions").map { |r| r.fetch("kind") }.sort
    params = document.fetch("effective_bindings").first.fetch("effective_parameters")
    assert_equal 0.5, params.fetch("temperature")
    assert_equal 32, params.fetch("max_output_tokens")
    assert_equal 409, redeem(grant).status
    assert_equal 404, redeem(signed(claims.merge("sub" => "other", "jti" => "other-profile"))).status
    assert_equal 404, redeem(signed(claims.merge("core_revision_id" => @revision.id, "jti" => "wrong-pin"))).status

    # A partially missing set of pins must not pass the live dispatch gate.
    ids = document.fetch("revisions").map { |r| r.fetch("id") }
    valid = Core::ExecutionGrant.authorize_pinned!(subject_issuer: @issuer, subject_id: "owner",
      revision_ids: ids, job_id: "job:123")
    assert_equal true, valid.fetch(:authorized)
    @registry.set_paused!(@profile.id, generation: @profile.reload.generation, paused: true)
    blocked = Core::ExecutionGrant.authorize_pinned!(subject_issuer: @issuer, subject_id: "owner",
      revision_ids: ids, job_id: "job:123")
    assert_equal false, blocked.fetch(:authorized)
    @registry.set_paused!(@profile.id, generation: @profile.reload.generation, paused: false)
    assert Core::ExecutionGrant.authorize_pinned!(subject_issuer: @issuer, subject_id: "owner",
      revision_ids: ids, job_id: "job:123").fetch(:authorized)
    missing = Core::ExecutionGrant.authorize_pinned!(subject_issuer: @issuer, subject_id: "owner",
      revision_ids: ids + [Core::Revision.maximum(:id) + 100], job_id: "job:123")
    assert_equal false, missing.fetch(:authorized)
    assert_equal "revision_missing", missing.fetch(:reason)
  end

  def test_execution_rejects_wrong_scope_audience_client_resource_and_actor
    assert_equal 401, redeem(signed("aud" => "core-api")).status
    assert_equal 401, redeem(signed("scope" => "core.registry.use")).status
    assert_equal 401, redeem(signed("client_id" => "gateway")).status
    assert_equal 401, redeem(signed("act" => { "sub" => "spiffe://security.example.internal/workload/other" })).status
    assert_equal 401, redeem(signed("act" => nil)).status
    assert_equal 401, redeem(signed("acr" => "aal1")).status
    assert_equal 401, redeem(signed({}, { "x5c" => ["Zm9v"] })).status
    assert_equal 404, redeem(signed("core_revision_id" => @revision.id + 1)).status
    assert_equal 404, redeem(signed("sub" => "other")).status
    assert_equal 0, Core::ExecutionRedemption.count
    ENV.delete("CORE_OIDC_EXECUTION_AUDIENCE")
    assert_equal 503, redeem(signed).status
  end

  def test_execution_peer_san_enforcement
    ENV["CORE_EXECUTION_REQUIRE_PEER_SAN"] = "1"
    assert_equal 401, redeem(signed("jti" => "no-cert")).status

    key = OpenSSL::PKey::RSA.generate(2048)
    cert = OpenSSL::X509::Certificate.new
    cert.version = 2
    cert.serial = 1
    cert.subject = OpenSSL::X509::Name.parse("/CN=backend")
    cert.issuer = cert.subject
    cert.public_key = key.public_key
    cert.not_before = Time.now - 60
    cert.not_after = Time.now + 3600
    ef = OpenSSL::X509::ExtensionFactory.new
    ef.subject_certificate = cert
    ef.issuer_certificate = cert
    cert.add_extension(ef.create_extension("subjectAltName", "URI:spiffe://security.example.internal/workload/backend"))
    cert.sign(key, OpenSSL::Digest::SHA256.new)

    ok = @http.post("https://core.invalid/core/v1/execution-snapshot",
      "HTTP_AUTHORIZATION" => "Bearer #{signed("jti" => "with-cert")}",
      "puma.peercert" => cert)
    assert_equal 200, ok.status
  ensure
    ENV.delete("CORE_EXECUTION_REQUIRE_PEER_SAN")
  end

  def test_historical_revision_redemption_and_default_params_precedence
    # Create a model whose default_params.max_output_tokens (48) is lower than model ceiling (128).
    conn_rev = Core::Revision.where(kind: "connection").last
    _, prec_model = @registry.create!(name: "PrecModel", kind: "model", dependency_id: conn_rev.id,
      settings: { "model_code" => "prec", "context_window" => 256, "max_output_tokens" => 128,
        "default_params" => { "max_output_tokens" => 48, "temperature" => 0.4 } })
    _, newer_profile_rev = @registry.revise!(@profile.id, generation: @profile.reload.generation,
      settings: {}, bindings: [{ "model_revision_id" => prec_model.id, "role" => "primary", "priority" => 0 }])
    @registry.activate!(@profile.id, generation: @profile.reload.generation, revision_id: newer_profile_rev.id)

    # Normal redemption for the old (non-active) @profile_revision fails 404.
    old_claims = { "core_resource_id" => @profile.id, "core_revision_id" => @profile_revision.id, "jti" => "hist-1" }
    assert_equal 404, redeem(signed(old_claims)).status

    # Explicit historical_retry redemption succeeds for the exact pinned historical revision without substituting active.
    hist_res = @http.post("https://core.invalid/core/v1/execution-snapshot",
      "HTTP_AUTHORIZATION" => "Bearer #{signed(old_claims.merge("jti" => "hist-2"))}",
      "CONTENT_TYPE" => "application/json",
      input: JSON.generate(mode: "historical_retry"))
    assert_equal 200, hist_res.status, hist_res.body
    hist_doc = JSON.parse(hist_res.body)
    assert_equal @profile_revision.id, hist_doc.fetch("root_revision_id")

    # Active newer revision preserves default_params.max_output_tokens (48), not overwritten by ceiling (128).
    new_claims = { "core_resource_id" => @profile.id, "core_revision_id" => newer_profile_rev.id, "jti" => "prec-1" }
    new_res = redeem(signed(new_claims))
    assert_equal 200, new_res.status, new_res.body
    assert_equal 48, JSON.parse(new_res.body).fetch("effective_bindings").first.dig("effective_parameters", "max_output_tokens")
  end

  private

  def signed(overrides = {}, header_overrides = {})
    now = Time.now.to_i
    payload = { "iss" => @issuer, "sub" => "owner", "aud" => "core-execution", "iat" => now,
      "exp" => now + 45, "jti" => "grant-fixture", "client_id" => "backend-fixture",
      "scope" => "core.registry.execute", "core_resource_id" => @strategy.id,
      "core_revision_id" => @revision.id, "core_job_id" => "job:123",
      "acr" => "aal2", "act" => { "sub" => "spiffe://security.example.internal/workload/backend" } }.merge(overrides)
    JWT.encode(payload, @key, "RS256", { kid: "synthetic", typ: "at+jwt" }.merge(header_overrides))
  end

  def redeem(token)
    @http.post("https://core.invalid/core/v1/execution-snapshot", "HTTP_AUTHORIZATION" => "Bearer #{token}")
  end
end
