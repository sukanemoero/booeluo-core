# Run with Rails runner against a disposable PostgreSQL database only.
require "minitest/autorun"
require "rack/mock"

class CoreAcceptance < Minitest::Test
  def setup
    unless ActiveRecord::Base.connection_db_config.database == "core_acceptance"
      raise "Core acceptance requires the disposable core_acceptance database"
    end
    @db = ActiveRecord::Base.connection
    @db.begin_transaction(joinable: false)
    @operator_env = ENV.to_h.slice("CORE_ACCOUNT_OPERATOR", "CORE_ACCOUNT_OPERATOR_ROLE")
    ENV.update("CORE_ACCOUNT_OPERATOR" => "enabled", "CORE_ACCOUNT_OPERATOR_ROLE" => @db.select_value("SELECT current_user"))
    @operator = Core::AccountOperator.new(operator_ref: "acceptance", evidence_ref: "synthetic:ownership")
    suffix = name == "test_concurrent_cas_has_one_winner" ? "-cas" : ""
    @alice = seed_user("alice#{suffix}")
    @bob = seed_user("bob#{suffix}")
    @operator.link!(user_id: @alice.id, issuer: "https://issuer.invalid", subject: "alice-sub#{suffix}")
    @operator.link!(user_id: @bob.id, issuer: "https://issuer.invalid", subject: "bob-sub#{suffix}")
    @registry = Core::Registry.new(@alice)
  end

  def teardown
    @db.rollback_transaction if @db&.transaction_open?
    if @operator_env
      ENV.delete("CORE_ACCOUNT_OPERATOR")
      ENV.delete("CORE_ACCOUNT_OPERATOR_ROLE")
      ENV.update(@operator_env)
    end
  end

  def test_immutable_identity_and_opaque_session
    assert_equal @alice.id, Core::Identity.user_for("iss" => "https://issuer.invalid", "sub" => "alice-sub", "iat" => Time.now.to_i).id
    assert_nil Core::Identity.user_for("iss" => "https://issuer.invalid", "sub" => "alice")
    assert_raises(Core::AccountOperator::Conflict) do
      @operator.link!(user_id: @bob.id, issuer: "https://issuer.invalid", subject: "alice-sub")
    end
    @db.transaction(requires_new: true) do
      assert_raises(ActiveRecord::StatementInvalid) do
        Core::Identity.where(subject: "alice-sub").update_all(subject: "changed")
      end
      raise ActiveRecord::Rollback
    end
    token = Core::Session.issue!(@alice)
    assert_equal @alice.id, Core::Session.resolve(token).id
    refute Core::Session.exists?(token_digest: token)
    @operator.suspend!(user_id: @alice.id)
    assert_nil Core::Session.resolve(token)
    assert_nil Core::Identity.user_for("iss" => "https://issuer.invalid", "sub" => "alice-sub", "iat" => Time.now.to_i)
  end

  def test_registry_cas_denial_and_transitive_dependency
    connection, cr = @registry.create!(name: "Synthetic", kind: "connection",
      settings: { "endpoint" => "https://provider.invalid/v1", "protocol" => "https-json",
        "credential_ref" => "security:synthetic_reference" })
    model, mr = @registry.create!(name: "Model", kind: "model",
      settings: { "model_code" => "synthetic" }, dependency_id: cr.id)
    profile, pr = @registry.create!(name: "Profile", kind: "profile", settings: {},
      bindings: [{ "model_revision_id" => mr.id, "role" => "primary", "priority" => 0 }])
    @registry.activate!(profile.id, generation: 0, revision_id: pr.id)
    assert_raises(Core::Registry::Stale) { @registry.activate!(profile.id, generation: 0, revision_id: pr.id) }
    assert_raises(ActiveRecord::RecordNotFound) { @registry.activate!(profile.id, generation: 1, revision_id: mr.id) }
    assert_raises(ActiveRecord::RecordNotFound) { Core::Resource.permitted(@bob, "view").find(profile.id) }
    group = Core::Group.create!(name: "synthetic-readers")
    Core::Membership.create!(user_id: @bob.id, group_id: group.id)
    @registry.change_grant!(profile.id, generation: 1, permission: "use", group_id: group.id)
    @registry.change_grant!(model.id, generation: 0, permission: "use", user_id: @bob.id)
    assert_raises(ActiveRecord::RecordNotFound) { Core::Registry.new(@bob).authorize_use!(pr) }
    @registry.change_grant!(connection.id, generation: 0, permission: "use", user_id: @bob.id)
    assert_equal pr.id, Core::Registry.new(@bob).authorize_use!(pr).id
    refute Core::Resource.permitted(@bob, "view").exists?(connection.id)
    assert_raises(Core::Registry::Invalid) do
      @registry.create!(name: "Invalid", kind: "connection", settings: { "api_key" => "unaccepted" })
    end
  end

  def test_concurrent_cas_has_one_winner
    resource, revision = @registry.create!(name: "Concurrent", kind: "connection",
      settings: { "endpoint" => "https://provider.invalid/v1", "protocol" => "https-json",
        "credential_ref" => "security:concurrent_fixture" })
    # Other connections must see setup; these rows are isolated in the
    # disposable acceptance database and never run against an existing site.
    @db.commit_transaction
    ready = Queue.new
    start = Queue.new
    contenders = 2.times.map do
      Thread.new do
        ApplicationRecord.with_connection do
          ready << true
          start.pop
          actor = User.find(@alice.id)
          begin
            Core::Registry.new(actor).activate!(resource.id, generation: 0, revision_id: revision.id)
            :activated
          rescue Core::Registry::Stale
            :stale
          end
        end
      end
    end
    2.times { ready.pop }
    2.times { start << true }
    assert_equal [:activated, :stale], contenders.map(&:value).sort
    assert_equal 1, resource.reload.generation
  end

  def test_gate_rejects_model_publication_before_processing
    assert_raises(Core::IngestionGate::Unavailable) { Post.new(source: "https://unreachable.invalid").valid? }
    assert_raises(Core::IngestionGate::Unavailable) { InlineImage.new.valid? }
    assert_raises(Core::IngestionGate::Unavailable) { Post.new.file = StringIO.new("untrusted") }
    assert_raises(Core::IngestionGate::Unavailable) { Post.new.save!(validate: false) }
    refute Core::IngestionGate.available?
  end

  def test_oidc_fixture_claim_validation
    settings = {
      "ISSUER" => "https://issuer.invalid", "AUTHORIZATION_URL" => "https://issuer.invalid/auth",
      "TOKEN_URL" => "https://issuer.invalid/token", "JWKS_URL" => "https://issuer.invalid/jwks",
      "REDIRECT_URI" => "https://core.invalid/core/auth/callback", "CLIENT_ID" => "core-browser",
      "API_AUDIENCE" => "core-api", "API_CLIENTS" => "synthetic-gateway"
    }.transform_keys { |name| "CORE_OIDC_#{name}" }
    original = ENV.to_h.slice(*settings.keys)
    ENV.update(settings)
    Core::Oidc::JWKS_CACHE.clear
    oidc = Core::Oidc.new
    url, flow = oidc.start
    query = URI.decode_www_form(URI(url).query).to_h
    assert_equal "S256", query["code_challenge_method"]
    refute_equal flow.fetch("verifier"), query["code_challenge"]
    key = OpenSSL::PKey::RSA.generate(2048)
    jwk = JWT::JWK.new(key.public_key, kid: "synthetic")
    now = Time.now.to_i
    good = { "iss" => settings.fetch("CORE_OIDC_ISSUER"), "sub" => "alice-sub",
      "aud" => "core-browser", "iat" => now, "exp" => now + 60, "nonce" => flow.fetch("nonce") }
    token = JWT.encode(good, key, "RS256", kid: "synthetic")
    fixture = ->(uri, _) { uri.path == "/jwks" ? { "keys" => [jwk.export.transform_keys(&:to_s)] } : { "id_token" => token } }
    callback = { flow: flow, state: flow.fetch("state"), code: "synthetic-code",
      issuer: good.fetch("iss"), callback_url: settings.fetch("CORE_OIDC_REDIRECT_URI") }
    with_http_fixture(fixture) do
      assert_equal "alice-sub", oidc.finish(**callback).fetch("sub")
      assert_raises(Core::Oidc::Error) { oidc.finish(**callback) }
      http = Rack::MockRequest.new(Rails.application)
      base = "https://core.invalid"
      headers = { "REMOTE_ADDR" => "192.0.2.10" }
      login = http.get("#{base}/user/login", headers)
      assert_equal 200, login.status
      login_cookie = cookie_from(login)
      csrf = Nokogiri::HTML(login.body).at_css('form[action="/core/auth/start"] input[name="authenticity_token"]')["value"]
      started = http.post("#{base}/core/auth/start",
        headers.merge("HTTP_COOKIE" => login_cookie, params: { authenticity_token: csrf }))
      assert_equal 302, started.status
      auth_cookie = cookie_from(started)
      issued = URI.decode_www_form(URI(started["Location"]).query).to_h
      token = JWT.encode(good.merge("nonce" => issued.fetch("nonce")), key, "RS256", kid: "synthetic")
      query = URI.encode_www_form(state: issued.fetch("state"), code: "synthetic-code", iss: good.fetch("iss"))
      completed = http.get("#{base}/core/auth/callback?#{query}", headers.merge("HTTP_COOKIE" => auth_cookie))
      assert_equal 302, completed.status
      assert_match(/HttpOnly/i, completed["Set-Cookie"])
      assert_match(/Secure/i, completed["Set-Cookie"])
      assert_match(/SameSite=Lax/i, completed["Set-Cookie"])
      assert_equal 401, http.get("#{base}/core/v1/resources", headers.merge("HTTP_COOKIE" => auth_cookie)).status
      authenticated = headers.merge("HTTP_COOKIE" => cookie_from(completed))
      assert_equal 200, http.get("#{base}/core/v1/resources", authenticated).status
      page = http.get("#{base}/user/login", authenticated)
      csrf = Nokogiri::HTML(page.body).at_css('meta[name="csrf-token"]')["content"]
      authenticated = headers.merge("HTTP_COOKIE" => cookie_from(page))
      creation = http.post("#{base}/core/v1/resources", authenticated.merge(
        "CONTENT_TYPE" => "application/json", "HTTP_X_CSRF_TOKEN" => csrf,
        input: JSON.generate(kind: "profile", name: "Missing bindings", settings: {})))
      assert_equal 422, creation.status
      creation = http.post("#{base}/core/v1/resources", authenticated.merge(
        "CONTENT_TYPE" => "application/json", "HTTP_X_CSRF_TOKEN" => csrf,
        input: JSON.generate(kind: "connection", name: "Native API", settings: {
          protocol: "https-json", endpoint: "https://provider.invalid/v1", credential_ref: "security:synthetic"
        })))
      assert_equal 201, creation.status
      response = JSON.parse(creation.body)
      assert_equal 0, response.fetch("generation")
      refute_includes creation.body, "security:synthetic"
      assert_management(http, base, authenticated, csrf)
      logout = http.delete("#{base}/session.json", authenticated.merge("HTTP_X_CSRF_TOKEN" => csrf))
      assert_equal 204, logout.status
      assert_equal 401, http.get("#{base}/core/v1/resources", authenticated).status
      token = JWT.encode(good, key, "RS256", kid: "synthetic")
      assert_raises(Core::Oidc::Error) { oidc.finish(**callback.merge(state: "x" * 43)) }
      assert_raises(Core::Oidc::Error) { oidc.access_token(token, scope: "core.registry.read") }
      api_claims = good.merge("aud" => "core-api", "client_id" => "synthetic-gateway", "scope" => "core.registry.read",
        "jti" => "synthetic-access-token")
      api_token = JWT.encode(api_claims, key, "RS256", kid: "synthetic", typ: "at+jwt")
      assert_equal "alice-sub", oidc.access_token(api_token, scope: "core.registry.read").fetch("sub")
      assert_raises(Core::Oidc::Error) { oidc.access_token(api_token, scope: "core.registry.use") }
      [
        good.merge("iss" => "https://other.invalid"),
        good.merge("aud" => "wrong"),
        good.merge("exp" => now - 1),
        good.merge("nonce" => "wrong")
      ].each do |claims|
        _, fresh_flow = oidc.start
        token = JWT.encode(claims.merge("nonce" => claims["nonce"] == "wrong" ? "wrong" : fresh_flow.fetch("nonce")),
          key, "RS256", kid: "synthetic")
        assert_raises(Core::Oidc::Error) { oidc.finish(**callback.merge(flow: fresh_flow, state: fresh_flow.fetch("state"))) }
      end
      _, fresh_flow = oidc.start
      token = JWT.encode(good.merge("nonce" => fresh_flow.fetch("nonce")), key, "RS256", kid: "unknown")
      assert_raises(Core::Oidc::Error) { oidc.finish(**callback.merge(flow: fresh_flow, state: fresh_flow.fetch("state"))) }
      _, fresh_flow = oidc.start
      token = JWT.encode(good.merge("nonce" => fresh_flow.fetch("nonce")),
        OpenSSL::PKey::RSA.generate(2048), "RS256", kid: "synthetic")
      assert_raises(Core::Oidc::Error) { oidc.finish(**callback.merge(flow: fresh_flow, state: fresh_flow.fetch("state"))) }
    end
  ensure
    settings&.each_key { |name| ENV.delete(name) }
    ENV.update(original || {})
    Core::Oidc::JWKS_CACHE.clear
  end

  def test_http_boundary_rejects_legacy_credentials_and_missing_csrf
    http = Rack::MockRequest.new(Rails.application)
    response = http.get("http://localhost/core/v1/capabilities")
    assert_equal 200, response.status
    refute JSON.parse(response.body).fetch("ingestion")

    response = http.get("http://localhost/core/v1/resources?login=alice&password_hash=synthetic-disabled")
    assert_equal 401, response.status
    assert_equal 410, http.get("http://localhost/user/reset_password.json").status
    assert_equal 410, http.get("http://localhost/settings/api.json").status
    ["post/activate", "post/update_batch", "post/undelete/1", "user/unblock"].each do |path|
      route = Rails.application.routes.recognize_path("/#{path}", method: :get)
      assert_equal "errors", route.fetch(:controller)
    end
    response = http.post("http://localhost/core/v1/resources", "CONTENT_TYPE" => "application/json", input: "{}")
    assert_equal 403, response.status
  end

  private

  def assert_management(http, base, authenticated, csrf)
    assert_equal 200, http.get("#{base}/core/manage?kind=connection", authenticated).status
    form = http.get("#{base}/core/manage/new", authenticated)
    assert_equal 200, form.status
    assert_includes form.body, "Create draft"
    assert_equal 403, http.get("#{base}/core/manage/accounts", authenticated.merge("HTTP_ACCEPT" => "application/json")).status

    creation = http.post("#{base}/core/manage", authenticated.merge("HTTP_X_CSRF_TOKEN" => csrf,
      params: { name: "Management draft", kind: "connection", configuration: JSON.generate(settings: {
        protocol: "https-json", endpoint: "https://operator.invalid/v1", credential_ref: "security:management"
      }) }))
    assert_equal 303, creation.status
    page = http.get(creation["Location"], authenticated)
    assert_equal 200, page.status
    assert_includes page.body, "Management draft"
    refute_includes page.body, "security:management"
    button = Nokogiri::HTML(page.body).at_css('form[action$="/activation"]')
    activation = http.post("#{base}#{button["action"]}", authenticated.merge(params: {
      authenticity_token: button.at_css('input[name="authenticity_token"]')["value"],
      generation: button.at_css('input[name="generation"]')["value"],
      revision_id: button.at_css('input[name="revision_id"]')["value"]
    }))
    assert_equal 303, activation.status
  end

  def cookie_from(response)
    Array(response["Set-Cookie"]).flat_map { |value| value.split("\n") }
      .find { |value| value.start_with?("__Host-core_") }.split(";", 2).first
  end

  def with_http_fixture(fixture)
    original = Core::HttpsJson.method(:request)
    Core::HttpsJson.define_singleton_method(:request, fixture)
    yield
  ensure
    Core::HttpsJson.define_singleton_method(:request, original)
  end

  def seed_user(name)
    id = @db.select_value(<<~SQL)
      INSERT INTO users (name, name_normalized, password_hash, level)
      VALUES (#{@db.quote(name)}, #{@db.quote(name)}, 'synthetic-disabled', 20)
      RETURNING id
    SQL
    User.find(id)
  end
end
