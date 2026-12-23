module Core
  class Oidc
    class Error < StandardError; end
    class UnknownKey < Error; end

    class Flow < ApplicationRecord
      self.table_name = "core_oidc_flows"
    end

    JWKS_CACHE = ActiveSupport::Cache::MemoryStore.new(size: 256.kilobytes)
    JWKS_LOCK = Mutex.new
    JWKS_LIFETIME = 60.seconds
    JWKS_RETRY_DELAY = 5.seconds
    FLOW_LIFETIME = 5.minutes
    TOKEN_LIFETIME = 10.minutes

    def self.configured?
      %w[ISSUER AUTHORIZATION_URL TOKEN_URL JWKS_URL CLIENT_ID REDIRECT_URI].all? do |name|
        ENV["CORE_OIDC_#{name}"].present?
      end
    end

    def initialize
      raise Error, "OIDC is not configured" unless self.class.configured?

      @issuer = ENV.fetch("CORE_OIDC_ISSUER")
      HttpsJson.url(@issuer)
      @redirect = HttpsJson.url(ENV.fetch("CORE_OIDC_REDIRECT_URI"))
      raise Error, "invalid callback URI" unless @redirect.path == "/core/auth/callback"

      @client = ENV.fetch("CORE_OIDC_CLIENT_ID")
    end

    def start
      flow = {
        "state" => SecureRandom.urlsafe_base64(32), "nonce" => SecureRandom.urlsafe_base64(32),
        "verifier" => SecureRandom.urlsafe_base64(48), "created_at" => Time.now.to_i
      }
      url = HttpsJson.url(ENV.fetch("CORE_OIDC_AUTHORIZATION_URL"))
      url.query = URI.encode_www_form(
        response_type: "code", response_mode: "query", scope: "openid", client_id: @client, redirect_uri: @redirect.to_s,
        state: flow.fetch("state"), nonce: flow.fetch("nonce"), code_challenge_method: "S256",
        code_challenge: Base64.urlsafe_encode64(Digest::SHA256.digest(flow.fetch("verifier")), padding: false)
      )
      Flow.create!(state_digest: Digest::SHA256.hexdigest(flow.fetch("state")),
        expires_at: Time.at(flow.fetch("created_at")) + FLOW_LIFETIME)
      [url.to_s, flow]
    end

    def finish(flow:, state:, code:, issuer:, callback_url:, authorization_error: false)
      unless flow.is_a?(Hash) && state.is_a?(String) && state.match?(/\A[A-Za-z0-9_-]{43}\z/) &&
          flow["state"].is_a?(String) && ActiveSupport::SecurityUtils.secure_compare(flow["state"], state) &&
          flow["created_at"].is_a?(Integer) && (0...FLOW_LIFETIME.to_i).cover?(Time.now.to_i - flow["created_at"]) &&
          flow["verifier"].is_a?(String) && flow["verifier"].match?(/\A[A-Za-z0-9_-]{64}\z/) &&
          flow["nonce"].is_a?(String) && flow["nonce"].match?(/\A[A-Za-z0-9_-]{43}\z/) &&
          issuer == @issuer && callback_url == @redirect.to_s
        raise Error, "invalid authorization response"
      end

      # Consuming only the cookie cannot stop a concurrent callback using a
      # copy of it. Consume the shared server-side flow before any exchange.
      consumed = Flow.where(state_digest: Digest::SHA256.hexdigest(state))
        .where("expires_at > ?", Time.current).delete_all
      raise Error, "expired or consumed authorization flow" unless consumed == 1
      if authorization_error || !code.is_a?(String) || !code.bytesize.between?(1, 2048)
        raise Error, "invalid authorization response"
      end

      url = HttpsJson.url(ENV.fetch("CORE_OIDC_TOKEN_URL"))
      request = Net::HTTP::Post.new(url)
      request.set_form_data(grant_type: "authorization_code", client_id: @client,
        code: code, redirect_uri: @redirect.to_s, code_verifier: flow.fetch("verifier"))
      claims = verify(HttpsJson.request(url, request)["id_token"], audience: @client, type: :id)
      raise Error, "invalid nonce" unless claims["nonce"] == flow.fetch("nonce")

      claims
    end

    def access_token(token, scope:)
      scoped_access_token(token, scope: scope, audience: ENV["CORE_OIDC_API_AUDIENCE"],
        clients: ENV["CORE_OIDC_API_CLIENTS"])
    end

    def execution_token(token, scope:)
      scoped_access_token(token, scope: scope, audience: ENV["CORE_OIDC_EXECUTION_AUDIENCE"],
        clients: ENV["CORE_OIDC_EXECUTION_CLIENTS"])
    end

    private

    def scoped_access_token(token, scope:, audience:, clients:)
      raise Error, "invalid API audience" unless audience.present? && audience != @client

      claims = verify(token, audience: audience, type: :access)
      unless claims["client_id"].is_a?(String) &&
          clients.to_s.split.include?(claims["client_id"]) &&
          claims["jti"].is_a?(String) && claims["jti"].bytesize.between?(1, 255) &&
          claims["scope"].is_a?(String) && claims["scope"].split.include?(scope)
        raise Error, "insufficient API scope"
      end
      claims
    end

    def verify(token, audience:, type:)
      raise Error, "invalid token" unless token.is_a?(String) && token.bytesize.between?(1, 8192)

      # The unverified header is used only to select a pinned issuer key.
      _, header = JWT.decode(token, nil, false)
      kid = header["kid"]
      unless kid.is_a?(String) && kid.bytesize.between?(1, 128) && header["alg"] == "RS256" &&
          !header.key?("crit") && !header.key?("jku") && !header.key?("jwk") && !header.key?("x5u") && !header.key?("x5c") &&
          (type == :access ? %w[at+jwt application/at+jwt].include?(header["typ"]) : [nil, "JWT"].include?(header["typ"]))
        raise Error, "invalid token header"
      end

      endpoint = HttpsJson.url(ENV.fetch("CORE_OIDC_JWKS_URL"))
      key_set = signing_keys(endpoint)
      begin
        claims = decode_signed(token, key_set.fetch(:keys), kid, audience)
      rescue UnknownKey, JWT::VerificationError
        # Allow one coalesced, rate-limited refresh for a new kid or a
        # replacement under an existing kid. Always verify again.
        refreshed = signing_keys(endpoint, previous: key_set.fetch(:version))
        raise if refreshed.fetch(:version) == key_set.fetch(:version)

        claims = decode_signed(token, refreshed.fetch(:keys), kid, audience)
      end

      now = Time.now.to_i
      unless Array(claims["aud"]) == [audience] && claims["sub"].is_a?(String) &&
          claims["sub"].ascii_only? && claims["sub"].match?(/\A[\x20-\x7e]{1,255}\z/) &&
          !claims["sub"].blank? && claims["iat"].is_a?(Integer) && claims["exp"].is_a?(Integer) &&
          claims["iat"] <= now && (1..TOKEN_LIFETIME.to_i).cover?(claims["exp"] - claims["iat"]) &&
          (!claims.key?("nbf") || claims["nbf"].is_a?(Integer)) &&
          (type != :id || !claims.key?("azp") || claims["azp"] == @client)
        raise Error, "invalid token claims"
      end

      claims
    rescue JWT::DecodeError, JWT::JWKError, OpenSSL::OpenSSLError, ArgumentError, TypeError
      raise Error, "unverifiable token"
    end

    def signing_keys(endpoint, previous: nil)
      cache_key = [@issuer, endpoint.to_s]
      if !previous && (cached = JWKS_CACHE.read(cache_key))
        return cached
      end

      JWKS_LOCK.synchronize do
        cached = JWKS_CACHE.read(cache_key)
        return cached if cached && cached.fetch(:version) != previous

        attempted = ["fetch", *cache_key]
        if JWKS_CACHE.exist?(attempted)
          return cached if cached

          raise Error, "signing keys unavailable"
        end

        JWKS_CACHE.write(attempted, true, expires_in: JWKS_RETRY_DELAY)
        keys = HttpsJson.request(endpoint, Net::HTTP::Get.new(endpoint))["keys"]
        raise Error, "invalid key set" unless keys.is_a?(Array) && keys.length.between?(1, 32)

        key_set = { version: Process.clock_gettime(Process::CLOCK_MONOTONIC, :nanosecond), keys: keys }
        JWKS_CACHE.write(cache_key, key_set, expires_in: JWKS_LIFETIME)
        key_set
      end
    end

    def decode_signed(token, keys, kid, audience)
      matches = keys.select { |key| key.is_a?(Hash) && key["kid"] == kid }
      raise UnknownKey, "unknown signing key" if matches.empty?

      jwk = matches.one? && matches.first
      unless jwk && jwk["kty"] == "RSA" && [nil, "RS256"].include?(jwk["alg"]) &&
          [nil, "sig"].include?(jwk["use"]) && [nil, ["verify"]].include?(jwk["key_ops"]) && !jwk.key?("d")
        raise Error, "invalid signing key"
      end

      key = JWT::JWK.import(jwk).verify_key
      raise Error, "invalid signing key size" unless (2048..4096).cover?(key.n.num_bits)

      claims, = JWT.decode(token, key, true, algorithms: ["RS256"], iss: @issuer,
        verify_iss: true, aud: audience, verify_aud: true, verify_expiration: true,
        verify_not_before: true, required_claims: %w[iss sub aud exp iat])
      claims
    end
  end
end
