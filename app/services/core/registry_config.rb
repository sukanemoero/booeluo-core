module Core
  class RegistryConfig
    TOKEN_LIMIT = 1_048_576

    def self.validate!(kind, settings)
      case kind
      when "connection"
        fields!(settings, %w[protocol endpoint credential_ref], %w[connect_timeout_seconds read_timeout_seconds])
        endpoint = settings.fetch("endpoint")
        credential = settings.fetch("credential_ref")
        invalid! unless settings["protocol"] == "https-json" &&
          endpoint.is_a?(String) && endpoint.bytesize <= 512 &&
          credential.is_a?(String) && credential.match?(/\Asecurity:[a-zA-Z0-9_-]{1,96}\z/)
        HttpsJson.url(endpoint)
        optional_integer!(settings, "connect_timeout_seconds", 1..30)
        optional_integer!(settings, "read_timeout_seconds", 1..120)
      when "model"
        fields!(settings, %w[model_code], %w[context_window max_output_tokens])
        code = settings.fetch("model_code")
        invalid! unless code.is_a?(String) && code.match?(/\A[a-zA-Z0-9_.\/-]{1,120}\z/)
        optional_integer!(settings, "context_window", 1..TOKEN_LIMIT)
        optional_integer!(settings, "max_output_tokens", 1..settings.fetch("context_window", TOKEN_LIMIT))
      when "profile"
        fields!(settings, [], %w[overrides])
        overrides = settings.fetch("overrides", {})
        fields!(overrides, [], %w[temperature top_p max_output_tokens])
        optional_number!(overrides, "temperature", 0..2)
        optional_number!(overrides, "top_p", 0..1)
        invalid! if overrides["top_p"] == 0
        optional_integer!(overrides, "max_output_tokens", 1..TOKEN_LIMIT)
      when "strategy"
        fields!(settings, %w[semantics_version timeout_seconds], %w[max_attempts selection])
        invalid! unless settings["semantics_version"] == 1 && integer?(settings["timeout_seconds"], 1..120)
        optional_integer!(settings, "max_attempts", 1..5)
        invalid! unless %w[ordered primary_only].include?(settings.fetch("selection", "ordered"))
      else
        invalid!
      end
      settings
    rescue HttpsJson::Error
      invalid!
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
        public_fields = %w[protocol connect_timeout_seconds read_timeout_seconds]
        public_fields << "endpoint" if endpoint
        settings.slice(*public_fields).merge("credential_configured" => settings["credential_ref"].present?)
      when "model"
        settings.slice("model_code", "context_window", "max_output_tokens")
      when "profile"
        return {} unless settings["overrides"].is_a?(Hash)

        { "overrides" => settings["overrides"].slice("temperature", "top_p", "max_output_tokens") }
      when "strategy"
        settings.slice("semantics_version", "timeout_seconds", "max_attempts", "selection")
      end
    end

    def self.fields!(value, required, optional = [])
      invalid! unless value.is_a?(Hash) && (required - value.keys).empty? &&
        (value.keys - required - optional).empty?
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

    private_class_method :fields!, :optional_integer!, :optional_number!, :integer?, :invalid!
  end
end
