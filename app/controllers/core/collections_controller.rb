module Core
  class CollectionsController < PersonalController
    rescue_from Collection::KeyConflict do
      render json: { error: { code: "idempotency_conflict" } }, status: :conflict
    end

    def index
      query = request.query_parameters
      q = query.fetch("q", "")
      limit = query.fetch("limit", "20")
      unless (query.keys - %w[q limit cursor]).empty? && q.is_a?(String) && q.size <= 100 &&
          !q.match?(/[[:cntrl:]]/) && limit.is_a?(String) && limit.match?(/\A(?:[1-9][0-9]?|100)\z/)
        raise Registry::Invalid
      end
      limit = limit.to_i
      scope = owned.order(:id)
      scope = scope.where("name ILIKE ?", "%#{Collection.sanitize_sql_like(q)}%") if q.present?
      purpose = "collection:#{@actor.id}:#{kind}:#{Digest::SHA256.hexdigest(q)}"
      verifier = ActiveSupport::MessageVerifier.new(Rails.application.key_generator.generate_key("personal_collections"),
        digest: "SHA256", serializer: JSON, url_safe: true)
      if query.key?("cursor")
        cursor = query["cursor"]
        raise Registry::Invalid unless cursor.is_a?(String) && cursor.match?(/\A[A-Za-z0-9_-]{1,512}\z/)
        anchor = verifier.verified(cursor, purpose: purpose)
        raise Registry::Invalid unless anchor.is_a?(Integer)
        scope = scope.where("id > ?", anchor)
      end
      rows = scope.limit(limit + 1).to_a
      page = rows.first(limit)
      token = verifier.generate(page.last.id, purpose: purpose) if rows.size > limit
      items = page.each_slice(10).flat_map do |batch|
        visible = Collection.visible_ids(@actor, batch.flat_map(&:post_ids).uniq)
        batch.map { |row| row.payload(@actor, visible: visible) }
      end
      render json: { items: items, next: token }
    end

    def show
      render json: owned.find(path_id(request.path_parameters[:id])).payload(@actor)
    end

    def create
      result = mutate(fields + %w[idempotency_key], required: required_fields + %w[idempotency_key]) do |body|
        key = body["idempotency_key"]
        raise Registry::Invalid unless key.is_a?(String) && key.match?(/\A[a-zA-Z0-9._:-]{1,128}\z/)
        digest = Digest::SHA256.hexdigest(JSON.generate(canonicalize(body)))
        row = owned.find_or_initialize_by(request_key: Digest::SHA256.hexdigest(key))
        if row.persisted?
          raise Collection::KeyConflict unless row.request_digest == digest
        else
          row.request_digest = digest
          row.replace!(@actor, body)
        end
        row.payload(@actor)
      end
      render json: result, status: :created
    end

    def update
      result = mutate(fields + %w[generation], required: required_fields + %w[generation]) do |body|
        row = owned.lock.find(path_id(request.path_parameters[:id]))
        check_generation!(row, body["generation"])
        row.replace!(@actor, body)
        row.payload(@actor)
      end
      render json: result
    end

    private

    def kind
      request.path_parameters.fetch(:collection_kind)
    end

    def owned
      Collection.where(user_id: @actor.id, kind: kind)
    end

    def fields
      kind == "manual" ? %w[name post_ids cover_post_id] : %w[name filters]
    end

    def required_fields
      fields - %w[cover_post_id]
    end

    def canonicalize(value)
      case value
      when Hash
        value.transform_keys(&:to_s).sort.to_h { |k, v| [k, canonicalize(v)] }
      when Array
        value.map { |item| canonicalize(item) }
      else
        value
      end
    end
  end
end
