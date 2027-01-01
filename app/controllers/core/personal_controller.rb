module Core
  # Inherit the native library's bearer/session and CSRF boundary. Serialize
  # account mutations with suspension/unlink, including concurrent first writes.
  class PersonalController < MediaController
    before_action :authenticate_library

    rescue_from Registry::Invalid do
      render json: { error: { code: "invalid_request" } }, status: :unprocessable_entity
    end
    rescue_from Registry::Stale do
      render json: { error: { code: "stale_generation" } }, status: :conflict
    end
    rescue_from ActiveRecord::Deadlocked, ActiveRecord::SerializationFailure do
      render json: { error: { code: "conflict" } }, status: :conflict
    end

    private

    def authenticate_library
      authenticate!(scope: request.get? || request.head? ? "core.library.read" : "core.library.write")
    end

    def mutate(allowed, required: allowed)
      body = request.request_parameters
      unless request.media_type == "application/json" && request.query_parameters.empty? &&
          request.raw_post.bytesize <= 16.kilobytes && (body.keys - allowed).empty? && (required - body.keys).empty?
        raise Registry::Invalid
      end
      with_library_actor { yield body }
    end

    def check_generation!(record, expected)
      raise Registry::Invalid unless expected.is_a?(Integer) && expected.between?(1, 2**53 - 1)
      raise Registry::Stale unless expected == record.generation
    end
  end
end
