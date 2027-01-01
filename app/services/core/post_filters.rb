module Core
  module PostFilters
    class Invalid < ArgumentError; end

    ADVANCED_KEYS = %w[match exclude min_width min_height].freeze
    KEYS = (%w[tags sort collection rating] + ADVANCED_KEYS).freeze
    DIMENSIONS = { "min_width" => :width, "min_height" => :height }.freeze
    TERMS = %w[tags exclude].freeze
    TAG = /\A[\p{L}\p{M}\p{N}_():\-]{1,80}\z/
    OPTIONS = {
      "match" => %w[exact contains], "sort" => %w[newest oldest],
      "collection" => %w[all favorites], "rating" => %w[s q e]
    }.freeze

    # Same allowlist for advanced library queries and saved collections.
    # Return a JSON-safe hash; omitted keys are preserved as omissions.
    def self.validate!(filters)
      raise Invalid unless filters.is_a?(Hash)

      normalized = {}
      all_terms = []
      filters.each do |key, value|
        raise Invalid unless key.is_a?(String) || key.is_a?(Symbol)

        key = key.to_s
        raise Invalid unless KEYS.include?(key) && !normalized.key?(key)

        if TERMS.include?(key)
          terms = parse_terms(value)
          all_terms.concat(terms)
          normalized[key] = terms.join(" ")
        elsif DIMENSIONS.key?(key)
          number = value
          number = value.to_i if value.is_a?(String) && value.ascii_only? && value.match?(/\A[1-9][0-9]{0,5}\z/)
          raise Invalid unless number.is_a?(Integer) && number.between?(1, 100_000)

          normalized[key] = number
        else
          raise Invalid unless OPTIONS.fetch(key).include?(value)

          normalized[key] = value
        end
      end
      raise Invalid if all_terms.size > 6 || all_terms.join(" ").length > 256

      normalized
    end

    def self.apply(scope, filters)
      DIMENSIONS.each do |key, column|
        scope = scope.where(column => filters[key]..) if filters.key?(key)
      end
      include_tags = filters.fetch("tags", "").split
      exclude_tags = filters.fetch("exclude", "").split
      if filters["match"] == "exact"
        scope = scope.has_all_tags(include_tags) unless include_tags.empty?
        unless exclude_tags.empty?
          scope = scope.where("NOT (COALESCE(posts.tags_array, '{}'::varchar[]) && ARRAY[?]::varchar[])", exclude_tags)
        end
      else
        include_tags.each do |tag|
          scope = scope.where("posts.cached_tags LIKE ?", "%#{Post.sanitize_sql_like(tag)}%")
        end
        exclude_tags.each do |tag|
          scope = scope.where("posts.cached_tags NOT LIKE ?", "%#{Post.sanitize_sql_like(tag)}%")
        end
      end
      scope
    end

    def self.parse_terms(value)
      raise Invalid unless value.is_a?(String) && value.valid_encoding? && value.bytesize <= 4096
      raise Invalid unless value.ascii_only? || value.encoding == Encoding::UTF_8
      raise Invalid if value.match?(/[[:cntrl:]]/)

      terms = value.split(/[ ]+/).reject(&:empty?).map(&:downcase)
      raise Invalid unless terms.all? { |term| TAG.match?(term) && !term.start_with?("-") }

      terms
    end
    private_class_method :parse_terms
  end
end
