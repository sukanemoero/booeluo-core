# Run with Rails runner against the disposable PostgreSQL fixture only.
require "minitest/autorun"
require "active_support/testing/time_helpers"

class CoreAccountOperationsTest < Minitest::Test
  include ActiveSupport::Testing::TimeHelpers

  ISSUER = "https://issuer.invalid"
  SUBJECT = "synthetic-subject"
  OPERATOR_ENV = %w[CORE_ACCOUNT_OPERATOR CORE_ACCOUNT_OPERATOR_ROLE].freeze
  OIDC_ENV = %w[ISSUER AUTHORIZATION_URL TOKEN_URL JWKS_URL REDIRECT_URI CLIENT_ID API_AUDIENCE API_CLIENTS].freeze

  def setup
    unless ActiveRecord::Base.connection_db_config.database == "core_acceptance"
      raise "Core account tests require the disposable core_acceptance database"
    end

    @db = ActiveRecord::Base.connection
    @db.begin_transaction(joinable: false)
    @original_env = ENV.to_h.slice(*OPERATOR_ENV, *OIDC_ENV.map { |key| "CORE_OIDC_#{key}" })
    @database_role = @db.select_value("SELECT current_user")
    ENV.update("CORE_ACCOUNT_OPERATOR" => "enabled", "CORE_ACCOUNT_OPERATOR_ROLE" => @database_role)
    @operator = Core::AccountOperator.new(operator_ref: "synthetic-operator", evidence_ref: "review:001")
    Core::Oidc::JWKS_CACHE.clear
  end

  def teardown
    @db.rollback_transaction if @db&.transaction_open?
    if @original_env
      (OPERATOR_ENV + OIDC_ENV.map { |key| "CORE_OIDC_#{key}" }).each { |key| ENV.delete(key) }
      ENV.update(@original_env)
    end
    Core::Oidc::JWKS_CACHE.clear
  end

  def test_operator_opt_in_and_role_are_required
    id = native_user_id("operator-boundary")
    ENV.delete("CORE_ACCOUNT_OPERATOR")
    assert_raises(Core::AccountOperator::Disabled) { @operator.stage!(user_id: id) }
    ENV.update("CORE_ACCOUNT_OPERATOR" => "enabled", "CORE_ACCOUNT_OPERATOR_ROLE" => "wrong-role")
    assert_raises(Core::AccountOperator::Disabled) { @operator.stage!(user_id: id) }

    @db.execute("CREATE ROLE core_account_fixture_no_audit")
    @db.execute("SET LOCAL ROLE core_account_fixture_no_audit")
    ENV["CORE_ACCOUNT_OPERATOR_ROLE"] = "core_account_fixture_no_audit"
    assert_raises(Core::AccountOperator::Disabled) { @operator.stage!(user_id: id) }
    @db.execute("RESET ROLE")

    refute Core::Account.exists?(id)
    refute Core::AccountOperator::Event.exists?(user_id: id)
  end

  def test_provision_retries_are_atomic_and_do_not_link_a_matching_native_name
    legacy_id = native_user_id("by-native-name")
    assert_raises(Core::AccountOperator::Invalid) do
      @operator.provision!(name: "BY-NATIVE-NAME", issuer: ISSUER, subject: SUBJECT)
    end
    refute Core::Account.exists?(legacy_id)
    assert_nil Core::Identity.user_for(claims)

    account = @operator.provision!(name: "new-native-user", issuer: ISSUER, subject: SUBJECT)
    repeated = @operator.provision!(name: "new-native-user", issuer: ISSUER, subject: SUBJECT)
    assert_equal account.user_id, repeated.user_id
    refute_equal legacy_id, account.user_id
    assert_equal User.get_user_level(:member), account.user.level
    assert_equal "!", account.user.password_hash
    assert_nil account.user.api_key
    assert_empty account.user.email
    assert_equal account.user_id, Core::Identity.user_for(claims).id

    before = User.count
    assert_raises(Core::AccountOperator::Conflict) do
      @operator.provision!(name: "another-native-name", issuer: ISSUER, subject: SUBJECT)
    end
    assert_equal before, User.count
    events = Core::AccountOperator::Event.where(user_id: account.user_id)
    assert_equal ["provision"], events.pluck(:action)
    assert_equal [@database_role], events.pluck(:database_role)
    assert_equal ["review:001"], events.pluck(:evidence_ref)
  end

  def test_provision_rolls_back_native_user_when_audit_cannot_be_written
    @db.execute(<<~SQL)
      CREATE FUNCTION core_fixture_audit_failure() RETURNS trigger LANGUAGE plpgsql AS $$
      BEGIN
        RAISE EXCEPTION 'synthetic audit failure';
      END;
      $$;
      CREATE TRIGGER core_fixture_audit_failure BEFORE INSERT ON core_account_events
        FOR EACH ROW EXECUTE FUNCTION core_fixture_audit_failure();
    SQL
    count = User.count
    events = Core::AccountOperator::Event.count
    assert_raises(ActiveRecord::StatementInvalid) do
      @operator.provision!(name: "audit-rollback", issuer: ISSUER, subject: SUBJECT)
    end
    assert_equal count, User.count
    refute Core::Identity.exists?(issuer: ISSUER, subject: SUBJECT)
    assert_equal events, Core::AccountOperator::Event.count
  end

  def test_unlink_reserves_tuple_and_reactivation_requires_new_token
    id = native_user_id("reviewed-native")
    other_id = native_user_id("other-native")
    @operator.link!(user_id: other_id, issuer: ISSUER, subject: "unrelated-subject")
    separate_id = native_user_id("unlinked-native")
    assert_equal "pending", @operator.stage!(user_id: id).state
    assert_equal "failed", @operator.fail!(user_id: id).state
    assert_equal "active", @operator.link!(user_id: id, issuer: ISSUER, subject: SUBJECT).state
    @operator.link!(user_id: id, issuer: ISSUER, subject: SUBJECT)
    assert_equal "synthetic-disabled", User.find(id).password_hash

    old_claims = claims
    session = Core::Session.issue_for_identity!(old_claims)
    assert_equal id, Core::Session.resolve(session).id
    assert_equal "suspended", @operator.unlink!(user_id: id, issuer: ISSUER, subject: SUBJECT).state
    assert_nil Core::Session.resolve(session)
    assert_nil Core::Identity.user_for(old_claims)
    assert_raises(ActiveRecord::RecordNotFound) { Core::Session.issue_for_identity!(old_claims) }
    assert_raises(Core::AccountOperator::Conflict) { @operator.link!(user_id: separate_id, issuer: ISSUER, subject: SUBJECT) }
    refute Core::Account.exists?(separate_id)
    assert_equal other_id, Core::Identity.user_for(claims.merge("sub" => "unrelated-subject")).id

    account = @operator.reactivate!(user_id: id, issuer: ISSUER, subject: SUBJECT)
    assert_equal "active", account.state
    assert_nil Core::Identity.user_for(old_claims)
    assert_nil Core::Session.resolve(session)
    travel_to(Time.at(account.tokens_not_before)) do
      assert_equal id, Core::Identity.user_for(claims).id
      assert_equal id, Core::Session.resolve(Core::Session.issue_for_identity!(claims)).id
    end

    identity = Core::Identity.find_by!(issuer: ISSUER, subject: SUBJECT)
    assert_equal id, identity.user_id
    events = Core::AccountOperator::Event.where(user_id: id)
    assert_equal %w[stage fail link unlink reactivate], events.order(:id).pluck(:action)
    assert_raises(ActiveRecord::StatementInvalid) do
      @db.transaction(requires_new: true) { events.update_all(evidence_ref: "changed") }
    end
  end

  def test_group_membership_is_audited_idempotent_and_current
    id = native_user_id("member-native")
    account = @operator.stage!(user_id: id)
    group = @operator.create_group!(name: "synthetic-testers")
    assert_equal group.id, @operator.create_group!(name: group.name).id
    assert_raises(Core::AccountOperator::Conflict) { @operator.add_member!(group_id: group.id, user_id: id) }

    @operator.link!(user_id: id, issuer: ISSUER, subject: SUBJECT)
    2.times { @operator.add_member!(group_id: group.id, user_id: id) }
    assert_equal [group.id], account.groups.ids
    assert_equal [id], group.accounts.ids
    @operator.suspend!(user_id: id)
    2.times { @operator.remove_member!(group_id: group.id, user_id: id) }
    assert_empty account.groups.ids
    assert_equal %w[group_create member_add member_remove],
      Core::AccountOperator::Event.where(group_id: group.id).order(:id).pluck(:action)
  end

  def test_flow_replay_and_provider_error_do_not_exchange_twice
    configure_oidc
    key = OpenSSL::PKey::RSA.generate(2048)
    exchanges = 0
    oidc = Core::Oidc.new
    callback = start_flow(oidc)
    base_claims = claims
    with_oidc_https_fixture(lambda do |uri, _request|
      if uri.path == "/jwks"
        { "keys" => [public_jwk(key, "synthetic")] }
      else
        exchanges += 1
        token = JWT.encode(base_claims.merge("aud" => "core-browser", "nonce" => callback[:flow]["nonce"]),
          key, "RS256", kid: "synthetic")
        { "id_token" => token }
      end
    end) do
      assert_raises(Core::Oidc::Error) { oidc.finish(**callback.merge(issuer: "https://wrong.invalid")) }
      assert_equal 0, exchanges
      assert_equal SUBJECT, oidc.finish(**callback).fetch("sub")
      assert_raises(Core::Oidc::Error) { oidc.finish(**callback) }
      assert_equal 1, exchanges

      failed = start_flow(oidc)
      assert_raises(Core::Oidc::Error) { oidc.finish(**failed, authorization_error: true) }
      assert_raises(Core::Oidc::Error) { oidc.finish(**failed) }
      expired = start_flow(oidc)
      travel(Core::Oidc::FLOW_LIFETIME) do
        assert_raises(Core::Oidc::Error) { oidc.finish(**expired) }
      end
      assert_equal 1, exchanges
    end
  end

  def test_concurrent_callbacks_exchange_a_flow_once
    configure_oidc
    oidc = Core::Oidc.new
    callback = start_flow(oidc)
    key = OpenSSL::PKey::RSA.generate(2048)
    token = JWT.encode(claims.merge("aud" => "core-browser", "nonce" => callback[:flow]["nonce"]),
      key, "RS256", kid: "synthetic")
    jwk = public_jwk(key, "synthetic")
    exchanges = Queue.new
    ready = Queue.new
    start = Queue.new
    @db.commit_transaction

    with_oidc_https_fixture(lambda do |uri, _request|
      next({ "keys" => [jwk] }) if uri.path == "/jwks"

      exchanges << true
      { "id_token" => token }
    end) do
      contenders = 2.times.map do
        Thread.new do
          ApplicationRecord.with_connection do
            ready << true
            start.pop
            oidc.finish(**callback).fetch("sub")
          rescue Core::Oidc::Error
            "rejected"
          end
        end
      end
      2.times { ready.pop }
      2.times { start << true }
      assert_equal ["rejected", SUBJECT], contenders.map(&:value).sort
      assert_equal 1, exchanges.size
    end
  end

  def test_jwks_rotates_unknown_and_replaced_keys_with_bounded_fetches
    configure_oidc
    key = OpenSSL::PKey::RSA.generate(2048)
    next_key = OpenSSL::PKey::RSA.generate(2048)
    replacement = OpenSSL::PKey::RSA.generate(2048)
    keys = [public_jwk(key, "initial")]
    fetches = 0
    available = true
    oidc = Core::Oidc.new

    with_oidc_https_fixture(lambda do |_uri, _request|
      fetches += 1
      raise Core::HttpsJson::Error, "synthetic outage" unless available

      { "keys" => keys }
    end) do
      assert_equal SUBJECT, bearer(oidc, key, "initial").fetch("sub")
      keys = [public_jwk(next_key, "rotated")]
      assert_raises(Core::Oidc::Error) { bearer(oidc, next_key, "rotated") }
      assert_equal 1, fetches

      travel(Core::Oidc::JWKS_RETRY_DELAY + 1.second)
      assert_equal SUBJECT, bearer(oidc, next_key, "rotated").fetch("sub")
      assert_raises(Core::Oidc::Error) { bearer(oidc, key, "initial") }
      assert_equal 2, fetches

      keys = [public_jwk(replacement, "rotated")]
      travel(Core::Oidc::JWKS_RETRY_DELAY + 1.second)
      assert_equal SUBJECT, bearer(oidc, replacement, "rotated").fetch("sub")
      assert_raises(Core::Oidc::Error) { bearer(oidc, next_key, "rotated") }
      assert_equal 3, fetches

      available = false
      assert_equal SUBJECT, bearer(oidc, replacement, "rotated").fetch("sub")
      travel(Core::Oidc::JWKS_LIFETIME + 1.second)
      assert_raises(Core::HttpsJson::Error) { bearer(oidc, replacement, "rotated") }
      assert_raises(Core::Oidc::Error) { bearer(oidc, replacement, "rotated") }
      assert_equal 4, fetches
    end
  end

  private

  def native_user_id(name)
    @db.select_value(<<~SQL)
      INSERT INTO users (name, name_normalized, password_hash, level)
      VALUES (#{@db.quote(name)}, #{@db.quote(name)}, 'synthetic-disabled', 20)
      RETURNING id
    SQL
  end

  def claims
    now = Time.now.to_i
    { "iss" => ISSUER, "sub" => SUBJECT, "iat" => now, "exp" => now + 60 }
  end

  def configure_oidc
    settings = { "ISSUER" => ISSUER, "AUTHORIZATION_URL" => "#{ISSUER}/auth", "TOKEN_URL" => "#{ISSUER}/token",
      "JWKS_URL" => "#{ISSUER}/jwks", "REDIRECT_URI" => "https://core.invalid/core/auth/callback",
      "CLIENT_ID" => "core-browser", "API_AUDIENCE" => "core-api", "API_CLIENTS" => "synthetic-api" }
    ENV.update(settings.transform_keys { |key| "CORE_OIDC_#{key}" })
  end

  def start_flow(oidc)
    _, flow = oidc.start
    { flow: flow, state: flow.fetch("state"), code: "synthetic-code", issuer: ISSUER,
      callback_url: ENV.fetch("CORE_OIDC_REDIRECT_URI") }
  end

  def public_jwk(key, kid)
    JWT::JWK.new(key.public_key, kid: kid).export.transform_keys(&:to_s)
  end

  def bearer(oidc, key, kid)
    token = JWT.encode(claims.merge("aud" => "core-api", "client_id" => "synthetic-api",
      "jti" => "synthetic-token", "scope" => "core.registry.read"), key, "RS256", kid: kid, typ: "at+jwt")
    oidc.access_token(token, scope: "core.registry.read")
  end

  def with_oidc_https_fixture(fixture)
    original = Core::HttpsJson.method(:request)
    Core::HttpsJson.define_singleton_method(:request) { |uri, request| fixture.call(uri, request) }
    yield
  ensure
    Core::HttpsJson.define_singleton_method(:request, original)
  end
end
