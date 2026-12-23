module Core
  class RegistryConfig
    TOKEN_LIMIT = 1_048_576
    PROVIDERS = %w[openai_compatible openrouter groq litellm ollama vllm custom].freeze
    CAPABILITIES = %w[chat embeddings image_generation vision speech_to_text text_to_speech].freeze
    MODALITIES = %w[text image audio video].freeze
    CONNECTION_FIELDS = %w[provider dialect auth tls_policy_ref credential_version connect_timeout_seconds read_timeout_seconds
      max_request_bytes capabilities enabled].freeze
    MODEL_FIELDS = %w[display_name capabilities modalities embedding_dimensions context_window max_output_tokens].freeze
    STRATEGY_FIELDS = %w[max_attempts selection retry_backoff_ms max_concurrency budget_tokens].freeze

    def self.validate!(kind, settings)
      case kind
      when "connection"
        fields!(settings, %w[protocol endpoint credential_ref], CONNECTION_FIELDS)
        endpoint = settings.fetch("endpoint")
        credential = settings.fetch("credential_ref")
        invalid! unless settings["protocol"] == "https-json" &&
          endpoint.is_a?(String) && endpoint.bytesize <= 512 &&
          credential.is_a?(String) && credential.match?(/\Asecurity:[a-zA-Z0-9_-]{1,96}\z/)
        HttpsJson.url(endpoint)
        optional_choice!(settings, "provider", PROVIDERS)
        optional_choice!(settings, "dialect", %w[openai_v1 ollama_native custom_json])
        optional_choice!(settings, "auth", %w[bearer api_key_header])
        if settings.key?("tls_policy_ref")
          value = settings["tls_policy_ref"]
          invalid! unless value.is_a?(String) && value.match?(/\Asecurity:[a-zA-Z0-9_-]{1,96}\z/)
        end
        optional_integer!(settings, "credential_version", 1..1_000_000)
        optional_choice!(settings, "enabled", [true, false])
        optional_list!(settings, "capabilities", CAPABILITIES)
        optional_integer!(settings, "max_request_bytes", 1024..16_777_216)
        optional_integer!(settings, "connect_timeout_seconds", 1..30)
        optional_integer!(settings, "read_timeout_seconds", 1..120)
      when "model"
        fields!(settings, %w[model_code], MODEL_FIELDS)
        code = settings.fetch("model_code")
        invalid! unless code.is_a?(String) && code.match?(/\A[a-zA-Z0-9_.\/-]{1,120}\z/)
        if settings.key?("display_name")
          name = settings["display_name"]
          invalid! unless name.is_a?(String) && name.length.between?(1, 120) && !name.match?(/[[:cntrl:]]/)
        end
        optional_list!(settings, "capabilities", CAPABILITIES)
        optional_list!(settings, "modalities", MODALITIES)
        optional_integer!(settings, "embedding_dimensions", 1..65_536)
        invalid! if settings["embedding_dimensions"] && !Array(settings["capabilities"]).include?("embeddings")
        optional_integer!(settings, "context_window", 1..TOKEN_LIMIT)
        optional_integer!(settings, "max_output_tokens", 1..settings.fetch("context_window", TOKEN_LIMIT))
      when "profile"
        fields!(settings, [], %w[overrides])
        overrides = settings.fetch("overrides", {})
        validate_parameters!(overrides)
      when "strategy"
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

    def self.validate_parameters!(overrides)
      fields!(overrides, [], %w[temperature top_p max_output_tokens])
      optional_number!(overrides, "temperature", 0..2)
      optional_number!(overrides, "top_p", 0..1)
      invalid! if overrides["top_p"] == 0
      optional_integer!(overrides, "max_output_tokens", 1..TOKEN_LIMIT)
    end

    def self.validate_connection_capabilities!(model, connection)
      permitted = connection.fetch("capabilities", CAPABILITIES)
      invalid! unless connection.fetch("enabled", true) && (model.fetch("capabilities", []) - permitted).empty?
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
        public_fields = ["protocol", *(CONNECTION_FIELDS - %w[tls_policy_ref credential_version])]
        public_fields << "endpoint" if endpoint
        settings.slice(*public_fields).merge("credential_configured" => settings["credential_ref"].present?)
      when "model"
        settings.slice("model_code", *MODEL_FIELDS)
      when "profile"
        return {} unless settings["overrides"].is_a?(Hash)

        { "overrides" => settings["overrides"].slice("temperature", "top_p", "max_output_tokens") }
      when "strategy"
        settings.slice("semantics_version", "timeout_seconds", *STRATEGY_FIELDS)
      end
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
      invalid! unless (number.is_a?(Float) || number.is_a?(Integer)) && bounds.cover?(number)
    end

    def self.integer?(value, bounds)
      value.is_a?(Integer) && bounds.cover?(value)
    end

    def self.invalid!
      raise Registry::Invalid, "invalid registry configuration"
    end

    private_class_method :fields!, :optional_choice!, :optional_list!, :optional_integer!, :optional_number!, :integer?, :invalid!
  end
end
