module Core
  class Oidc
    class Error < StandardError; end

    JWKS_CACHE = ActiveSupport::Cache::MemoryStore.new(size: 256.kilobytes)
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
        response_type: "code", scope: "openid", client_id: @client, redirect_uri: @redirect.to_s,
        state: flow.fetch("state"), nonce: flow.fetch("nonce"), code_challenge_method: "S256",
        code_challenge: Base64.urlsafe_encode64(Digest::SHA256.digest(flow.fetch("verifier")), padding: false)
      )
      [url.to_s, flow]
    end

    def finish(flow:, state:, code:, issuer:, callback_url:)
      unless flow.is_a?(Hash) && state.is_a?(String) && state.bytesize == 43 &&
          ActiveSupport::SecurityUtils.secure_compare(flow.fetch("state"), state) &&
          (0..FLOW_LIFETIME.to_i).cover?(Time.now.to_i - flow.fetch("created_at")) &&
          issuer == @issuer && callback_url == @redirect.to_s && code.is_a?(String) &&
          code.bytesize.between?(1, 2048)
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
      audience = ENV["CORE_OIDC_API_AUDIENCE"].presence
      raise Error, "invalid API audience" unless audience && audience != @client

      claims = verify(token, audience: audience, type: :access)
      unless claims["client_id"].is_a?(String) &&
          ENV.fetch("CORE_OIDC_API_CLIENTS", "").split.include?(claims["client_id"]) &&
          claims["scope"].is_a?(String) && claims["scope"].split.include?(scope)
        raise Error, "insufficient API scope"
      end
      claims
    end

    private

    def verify(token, audience:, type:)
      raise Error, "invalid token" unless token.is_a?(String) && token.bytesize.between?(1, 8192)

      # The unverified header is used only to select a pinned issuer key.
      _, header = JWT.decode(token, nil, false)
      kid = header["kid"]
      unless kid.is_a?(String) && kid.bytesize.between?(1, 128) && header["alg"] == "RS256" &&
          !header.key?("crit") && !header.key?("jku") && !header.key?("jwk") && !header.key?("x5u") &&
          (type == :access ? %w[at+jwt application/at+jwt].include?(header["typ"]) : [nil, "JWT"].include?(header["typ"]))
        raise Error, "invalid token header"
      end

      endpoint = HttpsJson.url(ENV.fetch("CORE_OIDC_JWKS_URL"))
      keys = JWKS_CACHE.fetch(endpoint.to_s, expires_in: 60.seconds, skip_nil: true) do
        result = HttpsJson.request(endpoint, Net::HTTP::Get.new(endpoint))["keys"]
        raise Error, "invalid key set" unless result.is_a?(Array) && result.length.between?(1, 32)

        result
      end
      matches = keys.select { |key| key.is_a?(Hash) && key["kid"] == kid }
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
      now = Time.now.to_i
      unless Array(claims["aud"]) == [audience] && claims["sub"].is_a?(String) &&
          claims["sub"].bytesize.between?(1, 255) &&
          claims["iat"].is_a?(Integer) && claims["exp"].is_a?(Integer) &&
          claims["iat"] <= now && (1..TOKEN_LIFETIME.to_i).cover?(claims["exp"] - claims["iat"]) &&
          (!claims.key?("nbf") || claims["nbf"].is_a?(Integer)) &&
          (type != :id || [nil, @client].include?(claims["azp"]))
        raise Error, "invalid token claims"
      end

      claims
    rescue JWT::DecodeError, JWT::JWKError, OpenSSL::OpenSSLError, ArgumentError, TypeError
      raise Error, "unverifiable token"
    end
  end
end
