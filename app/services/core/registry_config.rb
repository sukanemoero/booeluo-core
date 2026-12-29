module Core
  class RegistryConfig
    TOKEN_LIMIT = 1_048_576
    PROVIDERS = %w[openai_compatible openrouter groq litellm ollama vllm custom].freeze
    DIALECTS = %w[openai_v1 ollama_native].freeze
    AUTH_MODES = %w[bearer api_key_header none].freeze
    CAPABILITIES = %w[chat embeddings image_generation vision speech_to_text text_to_speech content_rating regions rerank].freeze
    OLLAMA_NATIVE_CAPABILITIES = %w[chat vision embeddings content_rating regions].freeze
    MODALITIES = %w[text image audio video].freeze
    WORKFLOW_CONTRACTS = %w[analysis search].freeze
    SEARCH_REPRESENTATIONS = %w[embedding semantic affective subject region_embedding enriched].freeze
    SEARCH_ROLES = %w[query_embedding embedding semantic affective subject region_embedding enriched rerank].freeze
    ANALYSIS_ROLES = %w[primary vision content_rating embedding semantic affective subject region_detect region_embedding enriched compare].freeze
    SECRET_KEYS = %w[api_key secret password private_key client_key token pem authorization].freeze
    AUTH_HEADER_NAME_RE = /\A[A-Za-z][A-Za-z0-9_-]{1,63}\z/
    FORBIDDEN_AUTH_HEADERS = %w[
      authorization proxy-authorization proxy-authenticate proxy-connection
      connection keep-alive te trailer transfer-encoding upgrade
      host content-length content-type content-encoding accept accept-encoding expect
      cookie set-cookie forwarded x-real-ip via origin referer user-agent
      x-csrf-token x-xsrf-token x-core-bearer-token x-core-delegation-token x-core-resource-id
    ].freeze
    FORBIDDEN_AUTH_HEADER_PREFIXES = %w[sec- proxy- x-forwarded- cf-].freeze
    CONNECTION_FIELDS = %w[
      schema_version provider dialect auth auth_header_name tls_policy_ref tls_ca_ref
      tls_client_cert_ref tls_client_key_ref tls_policy_version credential_version
      endpoint_policy connect_timeout_seconds read_timeout_seconds max_request_bytes
      rate_limit_rpm max_concurrency budget_usd_daily zero_data_retention routing
      capabilities enabled
    ].freeze
    MODEL_FIELDS = %w[
      schema_version display_name upstream_revision capabilities modalities embedding_dimensions
      context_window max_output_tokens default_params pricing vector_space_id
      preprocessing_version content_rating_contract routing truncate
    ].freeze
    PROFILE_FIELDS = %w[schema_version workflow_contract workflow_version overrides search_config].freeze
    STRATEGY_FIELDS = %w[max_attempts selection retry_backoff_ms max_concurrency budget_tokens].freeze
    LOOPBACK_HOSTS = %w[127.0.0.1 ::1 localhost].freeze

    def self.validate!(kind, settings)
      case kind
      when "connection"
        invalid! unless settings.is_a?(Hash)
        reject_secret_keys!(settings)
        protocol = settings["protocol"]
        if protocol == "http-json"
          invalid! unless ENV["CORE_ALLOW_LOOPBACK_HTTP"] == "1"
          fields!(settings, %w[protocol endpoint], CONNECTION_FIELDS)
          invalid! if %w[credential_ref credential_version auth_header_name tls_policy_ref tls_policy_version tls_ca_ref tls_client_cert_ref tls_client_key_ref].any? { |key| settings.key?(key) }
          invalid! if settings.key?("auth") && settings["auth"] != "none"
          invalid! if settings["endpoint_policy"] == "public"
          endpoint = settings.fetch("endpoint")
          validate_loopback_http!(endpoint)
        else
          fields!(settings, %w[protocol endpoint credential_ref], CONNECTION_FIELDS)
          endpoint = settings.fetch("endpoint")
          credential = settings.fetch("credential_ref")
          invalid! unless protocol == "https-json" &&
            endpoint.is_a?(String) && endpoint.bytesize <= 512 &&
            credential.is_a?(String) && credential.match?(/\Asecurity:[a-zA-Z0-9_-]{1,96}\z/)
          HttpsJson.url(endpoint)
          optional_choice!(settings, "auth", %w[bearer api_key_header])
          auth_mode = settings.fetch("auth", "bearer")
          if auth_mode == "api_key_header"
            validate_auth_header_name!(settings["auth_header_name"])
          else
            invalid! if settings.key?("auth_header_name")
          end
        end
        optional_integer!(settings, "schema_version", 1..1)
        optional_choice!(settings, "provider", PROVIDERS)
        optional_choice!(settings, "dialect", DIALECTS)
        optional_choice!(settings, "endpoint_policy", %w[public private_approved])
        %w[tls_policy_ref tls_ca_ref tls_client_cert_ref tls_client_key_ref].each do |ref_key|
          if settings.key?(ref_key)
            value = settings[ref_key]
            invalid! unless value.is_a?(String) && value.match?(/\Asecurity:[a-zA-Z0-9_-]{1,96}\z/)
          end
        end
        has_cert = settings.key?("tls_client_cert_ref")
        has_key = settings.key?("tls_client_key_ref")
        invalid! if has_cert != has_key
        optional_integer!(settings, "credential_version", 1..1_000_000)
        optional_integer!(settings, "tls_policy_version", 1..1_000_000)
        optional_choice!(settings, "enabled", [true, false])
        optional_choice!(settings, "zero_data_retention", [true, false])
        optional_list!(settings, "capabilities", CAPABILITIES)
        if settings["dialect"] == "ollama_native"
          expected_auth = protocol == "http-json" ? "none" : "bearer"
          invalid! unless settings["provider"] == "ollama" && settings.fetch("auth", expected_auth) == expected_auth
          path = URI.parse(endpoint).path.to_s
          invalid! if path.match?(%r{/(?:api(?:/.*)?|v[0-9]+(?:/.*)?)\z})
          invalid! unless (settings.fetch("capabilities", []) - OLLAMA_NATIVE_CAPABILITIES).empty?
          invalid! if settings["zero_data_retention"] == true
        end
        optional_integer!(settings, "max_request_bytes", 1024..16_777_216)
        optional_integer!(settings, "connect_timeout_seconds", 1..30)
        optional_integer!(settings, "read_timeout_seconds", 1..120)
        optional_integer!(settings, "rate_limit_rpm", 1..100_000)
        optional_integer!(settings, "max_concurrency", 1..256)
        optional_number!(settings, "budget_usd_daily", 0..1_000_000)
        if settings.key?("routing")
          invalid! unless settings["provider"] == "openrouter"
          validate_routing!(settings["routing"])
          invalid! if settings["zero_data_retention"] == true && settings["routing"]["zdr"] == false
        end
      when "model"
        invalid! unless settings.is_a?(Hash)
        reject_secret_keys!(settings)
        fields!(settings, %w[model_code], MODEL_FIELDS)
        optional_integer!(settings, "schema_version", 1..1)
        code = settings.fetch("model_code")
        invalid! unless code.is_a?(String) && code.match?(/\A[a-zA-Z0-9_.\/:-]{1,120}\z/)
        optional_string!(settings, "display_name", 1..120)
        optional_string!(settings, "upstream_revision", 1..120)
        optional_string!(settings, "vector_space_id", 1..120)
        optional_string!(settings, "preprocessing_version", 1..64)
        optional_string!(settings, "content_rating_contract", 1..64)
        optional_list!(settings, "capabilities", CAPABILITIES)
        optional_list!(settings, "modalities", MODALITIES)
        optional_integer!(settings, "embedding_dimensions", 1..65_536)
        invalid! if settings["embedding_dimensions"] && !Array(settings["capabilities"]).include?("embeddings")
        optional_choice!(settings, "truncate", [true, false])
        invalid! if settings.key?("truncate") && !Array(settings["capabilities"]).include?("embeddings")
        optional_integer!(settings, "context_window", 1..TOKEN_LIMIT)
        ceiling = settings.fetch("context_window", TOKEN_LIMIT)
        optional_integer!(settings, "max_output_tokens", 1..ceiling)
        if settings.key?("default_params")
          validate_parameters!(settings["default_params"])
          default_max = settings["default_params"]["max_output_tokens"]
          max_allowed = settings.fetch("max_output_tokens", ceiling)
          invalid! if default_max && default_max > max_allowed
        end
        validate_pricing!(settings["pricing"]) if settings.key?("pricing")
        validate_routing!(settings["routing"]) if settings.key?("routing")
      when "profile"
        invalid! unless settings.is_a?(Hash)
        reject_secret_keys!(settings)
        fields!(settings, [], PROFILE_FIELDS)
        optional_integer!(settings, "schema_version", 1..1)
        optional_choice!(settings, "workflow_contract", WORKFLOW_CONTRACTS)
        optional_integer!(settings, "workflow_version", 1..1)
        invalid! if settings.key?("workflow_version") && !settings.key?("workflow_contract")
        overrides = settings.fetch("overrides", {})
        validate_parameters!(overrides)
        if settings.key?("search_config")
          invalid! unless settings["workflow_contract"] == "search"
          validate_search_config!(settings["search_config"])
        end
      when "strategy"
        invalid! unless settings.is_a?(Hash)
        reject_secret_keys!(settings)
        fields!(settings, %w[semantics_version timeout_seconds], STRATEGY_FIELDS)
        invalid! unless settings["semantics_version"] == 1 && integer?(settings["timeout_seconds"], 1..120)
        optional_integer!(settings, "max_attempts", 1..5)
        optional_integer!(settings, "retry_backoff_ms", 0..60_000)
        optional_integer!(settings, "max_concurrency", 1..16)
        optional_integer!(settings, "budget_tokens", 1..TOKEN_LIMIT)
        invalid! unless %w[ordered primary_only].include?(settings.fetch("selection", "ordered"))
      else
        invalid!
      end
      settings
    rescue HttpsJson::Error
      invalid!
    end

    def self.validate_auth_header_name!(header_name)
      invalid! unless header_name.is_a?(String) && header_name.match?(AUTH_HEADER_NAME_RE)
      normalized = header_name.downcase
      invalid! if FORBIDDEN_AUTH_HEADERS.include?(normalized)
      invalid! if FORBIDDEN_AUTH_HEADER_PREFIXES.any? { |prefix| normalized.start_with?(prefix) }
    end

    def self.validate_parameters!(overrides)
      fields!(overrides, [], %w[temperature top_p max_output_tokens])
      optional_number!(overrides, "temperature", 0..2)
      optional_number!(overrides, "top_p", 0..1)
      invalid! if overrides["top_p"] == 0
      optional_integer!(overrides, "max_output_tokens", 1..TOKEN_LIMIT)
    end

    def self.validate_binding_overrides!(overrides, model_settings: nil, connection_settings: nil)
      invalid! unless overrides.is_a?(Hash)
      reject_secret_keys!(overrides)
      fields!(overrides, [], %w[temperature top_p max_output_tokens routing])
      validate_parameters!(overrides.slice("temperature", "top_p", "max_output_tokens"))
      return unless overrides.key?("routing")

      validate_routing!(overrides["routing"])
      return unless connection_settings

      invalid! unless connection_settings["provider"] == "openrouter"
      effective_base = merge_routing_base(connection_settings, model_settings || {})
      validate_routing_narrowing!(overrides["routing"], effective_base,
        zdr_locked: connection_settings["zero_data_retention"] == true || effective_base["zdr"] == true)
    end

    def self.validate_search_config!(config)
      fields!(config, [], %w[target_representation query_modalities default_top_k rerank])
      optional_choice!(config, "target_representation", SEARCH_REPRESENTATIONS)
      optional_list!(config, "query_modalities", %w[text image])
      optional_integer!(config, "default_top_k", 1..100)
      return unless config.key?("rerank")

      rerank = config["rerank"]
      fields!(rerank, [], %w[enabled candidate_limit return_limit failure_policy])
      optional_choice!(rerank, "enabled", [true, false])
      optional_integer!(rerank, "candidate_limit", 1..128)
      optional_integer!(rerank, "return_limit", 1..100)
      optional_choice!(rerank, "failure_policy", %w[required optional])
      if rerank["candidate_limit"] && rerank["return_limit"]
        invalid! if rerank["return_limit"] > rerank["candidate_limit"]
      end
    end

    def self.validate_connection_capabilities!(model, connection)
      default_caps = connection["dialect"] == "ollama_native" ? OLLAMA_NATIVE_CAPABILITIES : CAPABILITIES
      permitted = connection.fetch("capabilities", default_caps)
      invalid! unless connection.fetch("enabled", true) && (model.fetch("capabilities", []) - permitted).empty?
      if connection["dialect"] == "ollama_native"
        modalities = Array(model["modalities"])
        capabilities = Array(model["capabilities"])
        invalid! unless (modalities - %w[text image]).empty?
        # Ollama native /api/embed is text-only; do not conflate multimodal chat with image embeddings.
        invalid! if capabilities.include?("embeddings") && modalities.include?("image")
      end
      if model.key?("routing")
        invalid! unless connection["provider"] == "openrouter"
        base = connection.fetch("routing", {})
        validate_routing_narrowing!(model["routing"], base,
          zdr_locked: connection["zero_data_retention"] == true || base["zdr"] == true)
      end
    end

    # A model or profile binding can narrow connection routing, not relax it.
    # Missing fields inherit. The execution adapter requires an effective OpenRouter allowlist.
    def self.validate_routing!(routing)
      fields!(routing, [], %w[only require_parameters data_collection zdr])
      if routing.key?("only")
        slugs = routing["only"]
        invalid! unless slugs.is_a?(Array) && slugs.size.between?(1, 4) &&
          slugs.uniq == slugs && slugs.all? { |slug| slug.is_a?(String) &&
            slug.match?(/\A[a-z0-9][a-z0-9._-]{0,63}(\/[a-z0-9][a-z0-9._-]{0,63}){0,3}\z/) }
      end
      optional_choice!(routing, "require_parameters", [true, false])
      optional_choice!(routing, "zdr", [true, false])
      optional_choice!(routing, "data_collection", ["deny"])
    end

    def self.validate_routing_narrowing!(child, base, zdr_locked: false)
      if base.key?("only") && child.key?("only")
        invalid! unless (child.fetch("only") - base.fetch("only")).empty?
      end
      invalid! if zdr_locked && child["zdr"] == false
      invalid! if base["require_parameters"] == true && child["require_parameters"] == false
      invalid! if base["data_collection"] == "deny" && child.key?("data_collection") && child["data_collection"] != "deny"
    end

    def self.merge_routing_base(connection_settings, model_settings)
      base = (connection_settings["routing"].is_a?(Hash) ? connection_settings["routing"] : {}).dup
      model_route = model_settings["routing"].is_a?(Hash) ? model_settings["routing"] : {}
      merged = base.merge(model_route)
      merged["zdr"] = true if connection_settings["zero_data_retention"] == true
      merged
    end

    def self.validate_overrides!(settings, models)
      tokens = settings.dig("overrides", "max_output_tokens")
      return unless tokens

      invalid! unless models.all? do |model|
        tokens <= model.settings.fetch("max_output_tokens", model.settings.fetch("context_window", TOKEN_LIMIT))
      end
    end

    def self.public_settings(kind, settings, endpoint: true)
      # Fail closed on malformed stored data before exposing any setting.
      validate!(kind, settings)
      case kind
      when "connection"
        # Security policy references and provider credentials only belong in a delegated snapshot.
        hidden = %w[tls_policy_ref tls_ca_ref tls_client_cert_ref tls_client_key_ref tls_policy_version credential_version]
        public_fields = ["protocol", *(CONNECTION_FIELDS - hidden)]
        public_fields << "endpoint" if endpoint
        settings.slice(*public_fields).merge("credential_configured" => settings["credential_ref"].present?)
      when "model"
        settings.slice("model_code", *MODEL_FIELDS)
      when "profile"
        result = settings.slice("schema_version", "workflow_contract", "workflow_version", "search_config")
        result["overrides"] = settings["overrides"].slice("temperature", "top_p", "max_output_tokens") if settings["overrides"].is_a?(Hash)
        result
      when "strategy"
        settings.slice("semantics_version", "timeout_seconds", *STRATEGY_FIELDS)
      end
    end

    def self.editor_settings(kind, settings)
      validate!(kind, settings)
      settings.deep_dup
    end

    def self.reject_secret_keys!(value)
      case value
      when Hash
        value.each do |k, v|
          key = k.to_s.downcase
          invalid! if SECRET_KEYS.include?(key)
          reject_secret_keys!(v)
        end
      when Array
        value.each { |item| reject_secret_keys!(item) }
      end
    end

    def self.validate_loopback_http!(endpoint)
      invalid! unless endpoint.is_a?(String) && endpoint.bytesize <= 512
      uri = URI.parse(endpoint)
      invalid! unless uri.scheme == "http" && LOOPBACK_HOSTS.include?(uri.hostname) &&
        uri.userinfo.nil? && uri.query.nil? && uri.fragment.nil?
    rescue URI::InvalidURIError
      invalid!
    end

    def self.validate_pricing!(pricing)
      fields!(pricing, [], %w[input_per_1m_usd output_per_1m_usd image_per_1m_usd request_usd currency provenance])
      invalid! if pricing.empty?
      optional_number!(pricing, "input_per_1m_usd", 0..10_000)
      optional_number!(pricing, "output_per_1m_usd", 0..10_000)
      optional_number!(pricing, "image_per_1m_usd", 0..10_000)
      optional_number!(pricing, "request_usd", 0..10_000)
      optional_choice!(pricing, "currency", ["USD"])
      optional_string!(pricing, "provenance", 1..120)
    end

    def self.optional_string!(settings, key, bounds)
      return unless settings.key?(key)

      value = settings[key]
      invalid! unless value.is_a?(String) && bounds.cover?(value.length) &&
        !value.match?(/[[:cntrl:]]/) && !value.strip.empty?
    end

    def self.fields!(value, required, optional = [])
      invalid! unless value.is_a?(Hash) && (required - value.keys).empty? &&
        (value.keys - required - optional).empty?
    end

    def self.optional_choice!(settings, key, choices)
      invalid! if settings.key?(key) && !choices.include?(settings[key])
    end

    def self.optional_list!(settings, key, choices)
      return unless settings.key?(key)

      value = settings[key]
      invalid! unless value.is_a?(Array) && value.size <= choices.size &&
        value.uniq == value && (value - choices).empty?
    end

    def self.optional_integer!(settings, key, bounds)
      invalid! if settings.key?(key) && !integer?(settings[key], bounds)
    end

    def self.optional_number!(settings, key, bounds)
      return unless settings.key?(key)

      number = settings.fetch(key)
      invalid! unless (number.is_a?(Float) || number.is_a?(Integer)) &&
        number.finite? && bounds.cover?(number)
    end

    def self.integer?(value, bounds)
      value.is_a?(Integer) && bounds.cover?(value)
    end

    def self.invalid!
      raise Registry::Invalid, "invalid registry configuration"
    end

    private_class_method :fields!, :optional_choice!, :optional_list!, :optional_integer!, :optional_number!, :optional_string!, :validate_pricing!, :validate_loopback_http!, :reject_secret_keys!, :validate_search_config!, :validate_routing_narrowing!, :integer?, :invalid!
  end
end
