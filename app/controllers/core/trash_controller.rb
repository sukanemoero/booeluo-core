module Core
  class TrashController < MediaController
    before_action :authenticate_admin!

    rescue_from TrashEntry::Conflict do |error|
      problem(error.message, :conflict)
    end
    rescue_from ActiveRecord::RecordNotUnique, ActiveRecord::Deadlocked, ActiveRecord::SerializationFailure do
      problem("conflict", :conflict)
    end

    def index
      query = request.query_parameters
      limit = query.fetch("limit", "20")
      unless (query.keys - %w[limit cursor]).empty? && limit.is_a?(String) && limit.match?(/\A(?:[1-9]\d?|100)\z/)
        return problem("invalid_request", :bad_request)
      end
      scope = TrashEntry.recoverable
      if query.key?("cursor")
        cursor = query["cursor"]
        return problem("invalid_cursor", :bad_request) unless cursor.is_a?(String) && cursor.match?(/\A[A-Za-z0-9_-]{1,512}\z/)

        anchor = TrashEntry.find_signed(cursor, purpose: cursor_purpose)
        return problem("invalid_cursor", :bad_request) unless anchor

        scope = scope.where("id < ?", anchor.id)
      end

      visible = visible_post_window(scope, limit.to_i, false) { |entry| authorized?(entry.post) && entry.post.is_deleted? }
      return problem("visibility_scan_limit", :service_unavailable) unless visible

      page = visible.first(limit.to_i)
      render json: { items: page.map(&:payload),
        next: (page.last.signed_id(purpose: cursor_purpose) if visible.size > page.size) }
    end

    def soft_delete
      body = request.request_parameters
      key = body["idempotency_key"]
      reason = body["reason"]
      unless valid_body?(%w[idempotency_key reason]) && key.is_a?(String) && key.match?(/\A[a-zA-Z0-9._:-]{1,128}\z/) &&
          reason.is_a?(String) && reason.present? && reason.length <= 256 && !reason.match?(/[[:cntrl:]]/)
        return problem("invalid_request", :unprocessable_entity)
      end

      result = mutate { |post| TrashEntry.soft_delete!(post, @actor, key, reason).payload }
      render json: result
    end

    def restore
      generation = request.request_parameters["generation"]
      unless valid_body?(%w[generation]) && generation.is_a?(Integer) && generation.between?(1, 2**53 - 1)
        return problem("invalid_request", :unprocessable_entity)
      end

      result = mutate { |post| TrashEntry.restore!(post, @actor, generation) }
      render json: result
    end

    private

    def authenticate_admin!
      reading = request.get? || request.head?
      authenticate!(scope: reading ? "core.library.read" : "core.library.write")
      return if performed?
      return problem("forbidden", :forbidden) unless @actor.is_admin?

      if !reading && @bearer_claims && ENV["CORE_EXECUTION_REQUIRE_AAL2"] != "0" && @bearer_claims["acr"] != "aal2"
        problem("step_up_required", :forbidden)
      end
    end

    def authorized?(post)
      post && %w[active pending deleted].include?(post.status) && !post.is_held? &&
        post.can_user_delete?(@actor) && post.can_be_seen_by?(@actor, show_deleted: true)
    end

    def mutate
      id = path_id(request.path_parameters[:post_id])
      raise ActiveRecord::RecordNotFound if id >= 2**31

      Post.transaction do
        @actor = User.lock.find(@actor.id)
        Account.active.lock.find(@actor.id)
        post = Post.lock.find(id)
        # Recheck identity under the same account lock used for suspension/unlink.
        if @bearer_claims
          raise Oidc::Error unless @bearer_claims.fetch("exp") > Time.current.to_i &&
            Identity.verified(@bearer_claims).exists?(user_id: @actor.id)
        else
          session = Session.for_token(@session_token).lock.find_by(user_id: @actor.id)
          raise Oidc::Error unless session && session.expires_at > Time.current && session.idle_until > Time.current
        end
        raise ActiveRecord::RecordNotFound unless @actor.is_admin? && authorized?(post)

        yield post
      end
    end

    def valid_body?(keys)
      request.media_type == "application/json" && request.query_parameters.empty? &&
        request.raw_post.bytesize <= 4096 && request.request_parameters.keys.sort == keys
    end

    def cursor_purpose
      "trash-v1:#{@actor.id}"
    end

    def problem(code, status)
      render json: { error: { code: code } }, status: status
    end
  end
end
