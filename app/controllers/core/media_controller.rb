module Core
  class MediaController < ActionController::Base
    TYPES = { "jpg" => "image/jpeg", "png" => "image/png", "webp" => "image/webp", "gif" => "image/gif" }.freeze

    wrap_parameters false
    protect_from_forgery with: :exception, unless: :bearer_request?
    before_action { response.headers["Cache-Control"] = "private, no-store" }

    rescue_from Oidc::Error, HttpsJson::Error do
      response.headers["WWW-Authenticate"] = "Bearer"
      render json: { error: { code: "authentication_required" } }, status: :unauthorized
    end
    rescue_from ActionController::InvalidAuthenticityToken do
      render json: { error: { code: "invalid_csrf" } }, status: :forbidden
    end
    rescue_from ActiveRecord::RecordNotFound do
      render json: { error: { code: "not_found" } }, status: :not_found
    end
    rescue_from ActiveRecord::Deadlocked, ActiveRecord::SerializationFailure do
      render json: { error: { code: "conflict" } }, status: :conflict
    end

    def me
      authenticate!(scope: "core.library.read")
      return if performed?

      account = Account.find_by(user_id: @actor.id)
      group_ids = Membership.where(user_id: @actor.id).pluck(:group_id)
      groups = group_ids.empty? ? [] : Group.where(id: group_ids).order(:id).map { |g| { id: g.id, name: g.name } }
      render json: {
        user_id: @actor.id,
        name: @actor.name,
        level: @actor.level,
        is_admin: @actor.is_admin?,
        account_state: account&.state || "unknown",
        groups: groups
      }
    end

    def posts
      authenticate!(scope: "core.library.read")
      return if performed?

      requested_limit = params.fetch(:limit, "40")
      requested_after = params.fetch(:after, "0")
      raise PostFilters::Invalid unless requested_limit.is_a?(String) && requested_after.is_a?(String)

      limit = [[requested_limit.to_i, 1].max, 100].min
      after_id = requested_after.to_i
      sort = params.fetch(:sort, "newest")
      collection = params.fetch(:collection, "all")
      raise PostFilters::Invalid unless %w[newest oldest].include?(sort) && %w[all favorites].include?(collection)

      query = request.query_parameters.slice(*PostFilters::KEYS)
      advanced = PostFilters::ADVANCED_KEYS.any? { |key| query.key?(key) }
      filters = PostFilters.validate!(query) if advanced

      oldest = sort == "oldest"
      scope = readable_post_scope
      scope = scope.where(oldest ? "id > ?" : "id < ?", after_id) if after_id > 0
      scope = PostFavorite.filter(scope, @actor.id) if collection == "favorites"
      rating = params[:rating].to_s
      scope = scope.where(rating: rating) if %w[s q e].include?(rating)
      scope = advanced ? PostFilters.apply(scope, filters) : legacy_tag_search(scope, params[:tags])
      visible = visible_post_window(scope, limit, oldest) { |post| readable_post?(post) }
      unless visible
        return render json: { error: { code: "visibility_scan_limit" } }, status: :service_unavailable
      end

      page = visible.first(limit)
      payload = {
        sort: sort, collection: collection,
        items: posts_json(page, favorites_only: collection == "favorites"),
        next: (page.last.id.to_s if visible.length > limit)
      }
      payload[:filters_applied] = true if advanced
      render json: payload
    rescue PostFilters::Invalid
      render json: { error: { code: "invalid_post_filter" } }, status: :bad_request
    end

    def show_post
      authenticate!(scope: "core.library.read")
      return if performed?

      post_id = path_id(params[:post_id])
      raise ActiveRecord::RecordNotFound if post_id >= 2**31

      post = Post.find(post_id)
      raise ActiveRecord::RecordNotFound unless readable_post?(post)

      render json: posts_json([post]).first
    end

    def favorite
      authenticate!(scope: "core.library.write")
      return if performed?

      unless request.media_type == "application/json" && request.query_parameters.empty?
        return render json: { error: { code: "invalid_request" } }, status: :bad_request
      end

      body = request.request_parameters
      choice = body["favorite"]
      unless body.keys == ["favorite"] && [true, false].include?(choice)
        return render json: { error: { code: "invalid_request" } }, status: :unprocessable_entity
      end

      post_id = path_id(request.path_parameters[:post_id])
      raise ActiveRecord::RecordNotFound if post_id >= 2**31

      with_library_actor do
        post = Post.lock.find(post_id)
        raise ActiveRecord::RecordNotFound unless readable_post?(post)

        PostFavorite.upsert({ user_id: @actor.id, post_id: post.id, favorite: choice },
          unique_by: [:user_id, :post_id])
      end

      render json: { post_id: post_id, is_favorite: choice }
    end

    def preview
      authenticate!(scope: "core.library.read")
      return if performed?

      post = Post.find(path_id(params[:post_id]))
      return head :not_found if post.status == "deleted" || !post.can_be_seen_by?(@actor)
      if (post.is_pending? || post.is_held?) && post.user_id != @actor.id && !@actor.is_janitor_or_higher?
        return head :not_found
      end

      operation = Ingestion.find_by(post_id: post.id)
      bytes = operation&.preview
      return head :not_found unless bytes.present?

      response.headers["Content-Security-Policy"] = "default-src 'none'; sandbox"
      response.headers["X-Content-Type-Options"] = "nosniff"
      response.headers["ETag"] = %("sha256:#{operation.preview_sha256}") if operation.preview_sha256.present?
      send_data bytes, disposition: "inline", type: "image/jpeg", filename: "#{post.md5}-preview.jpg"
    end

    def tags
      authenticate!(scope: "core.library.read")
      return if performed?

      requested_limit = params.fetch(:limit, "50")
      query = params.fetch(:q, "")
      unless requested_limit.is_a?(String) && query.is_a?(String) && !query.match?(/[[:cntrl:]]/)
        return render json: { error: { code: "invalid_tag_query" } }, status: :bad_request
      end

      limit = [[requested_limit.to_i, 1].max, 200].min
      rows = TagLookup.search(query.strip, limit, readable_post_scope) { |post| readable_post?(post) }
      render json: { items: rows, next: nil }
    rescue TagLookup::VisibilityScanLimit
      render json: { error: { code: "visibility_scan_limit" } }, status: :service_unavailable
    end

    def ingestions
      authenticate!(scope: "core.library.read")
      return if performed?

      # History needs only the receipt projection, never the original or preview bytes.
      scope = Ingestion.where(user_id: @actor.id)
        .select(:id, :created_at, :post_id, :sha256, :byte_count, :file_ext, :tags, :rating)
      # Reconcile an uncertain response by the caller's exact key, not by
      # scanning a bounded history page or exposing stored request-key hashes.
      if params.key?(:idempotency_key)
        if params.key?(:before) || params.key?(:limit)
          return render json: { error: { code: "invalid_receipt_query" } }, status: :bad_request
        end
        key = params[:idempotency_key]
        unless key.is_a?(String) && key.match?(/\A[a-zA-Z0-9._:-]{1,128}\z/)
          return render json: { error: { code: "invalid_idempotency_key" } }, status: :bad_request
        end
        op = scope.find_by(request_key: Digest::SHA256.hexdigest("key:#{key}"))
        return render json: { items: op ? [ingestion_json(op).merge(idempotency_key: key)] : [] }
      end

      requested = params.fetch(:limit, "50")
      unless requested.is_a?(String) && requested.match?(/\A(?:[1-9]|[1-4][0-9]|50)\z/)
        return render json: { error: { code: "invalid_receipt_limit" } }, status: :bad_request
      end
      if params.key?(:before)
        cursor = params[:before]
        unless cursor.is_a?(String) && cursor.match?(/\A[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}\z/)
          return render json: { error: { code: "invalid_receipt_cursor" } }, status: :bad_request
        end
        # A foreign or expired cursor cannot authorize or anchor another user's history.
        anchor = scope.find(cursor)
        scope = scope.where("(created_at, id) < (?, ?)", anchor.created_at, anchor.id)
      end
      limit = requested.to_i
      rows = scope.order(created_at: :desc, id: :desc).limit(limit + 1).to_a
      page = rows.first(limit)
      render json: {
        items: page.map { |op| ingestion_json(op) },
        next: (page.last.id if rows.size > limit)
      }
    end

    def show_ingestion
      authenticate!(scope: "core.library.read")
      return if performed?

      op = Ingestion.find_by!(id: params[:id], user_id: @actor.id)
      render json: ingestion_json(op)
    end

    def create_ingestion
      authenticate!(scope: "core.uploads.write")
      return if performed?

      idem_key = request.headers["Idempotency-Key"].to_s
      unless idem_key.match?(/\A[a-zA-Z0-9._:-]{1,128}\z/)
        return render json: { error: { code: "invalid_idempotency_key" } }, status: :bad_request
      end

      file = params[:file] || params.dig(:post, :file)
      tags = (params[:tags] || params.dig(:post, :tags) || "").to_s
      rating = (params[:rating] || params.dig(:post, :rating) || "safe").to_s
      return render json: { error: { code: "missing_file" } }, status: :bad_request unless file.is_a?(ActionDispatch::Http::UploadedFile)

      service = IngestionPublication.new(
        user: @actor,
        token: @session_token,
        bearer_claims: @bearer_claims,
        ip: request.remote_ip.presence || "127.0.0.1"
      )
      operation, replayed = service.call_with_replay(file: file, tags: tags, rating: rating, key: idem_key)
      post = operation.post
      render json: {
        ingestion_id: operation.id,
        idempotency_key: idem_key,
        post_id: post.id,
        md5: post.md5,
        sha256: operation.sha256,
        file_size: operation.byte_count,
        content_type: TYPES.fetch(operation.file_ext, "application/octet-stream"),
        status: "published",
        post_status: post.status,
        revision: 1
      }, status: replayed ? :ok : :created
    rescue IngestionPublication::TooLarge
      render json: { error: { code: "payload_too_large" } }, status: :payload_too_large
    rescue IngestionPublication::Conflict
      render json: { error: { code: "conflict" } }, status: :conflict
    rescue IngestionPublication::Forbidden
      render json: { error: { code: "forbidden" } }, status: :forbidden
    rescue IngestionPublication::Limited
      render json: { error: { code: "rate_limited" } }, status: :too_many_requests
    rescue IngestionWorkers::Rejected
      render json: { error: { code: "rejected" } }, status: :unprocessable_entity
    rescue IngestionGate::Unavailable
      render json: { error: { code: "ingestion_unavailable" } }, status: :service_unavailable
    end

    # The ingestion publication guard makes the original bytes, SHA-256
    # and native media fields immutable. This owner-scoped manifest is a
    # verified source descriptor, NOT consent to transfer or a worker grant.
    # Select metadata only: no original/preview bytes leave Core here.
    def analysis_source
      raise Oidc::Error unless bearer_request?
      authenticate!(scope: "core.library.read")
      return if performed?

      render json: NativeExecutionMedia.describe!(@actor, path_id(params[:post_id]))
    rescue NativeExecutionMedia::Conflict
      render json: { error: { code: "media_source_conflict" } }, status: :conflict
    end

    # Bounded metadata-only read for retrieval. Missing, hidden and changed
    # sources are omitted alike. No transfer permission or bytes are returned.
    def analysis_sources
      raise Oidc::Error unless bearer_request?
      authenticate!(scope: "core.library.read")
      return if performed?

      unless request.media_type == "application/json" && request.query_parameters.empty? &&
          request.raw_post.to_s.bytesize <= 4096
        return render json: { error: { code: "invalid_request" } }, status: :bad_request
      end
      body = request.request_parameters
      ids = body["post_ids"]
      include_metadata = body["include_metadata"]
      valid_keys = body.keys == ["post_ids"] || (body.keys.sort == %w[include_metadata post_ids] && [true, false].include?(include_metadata))
      unless valid_keys && ids.is_a?(Array) && ids.length.between?(1, 64) &&
          ids.uniq == ids && ids.all? { |id| id.is_a?(Integer) && id.between?(1, 2**63 - 1) }
        return render json: { error: { code: "invalid_request" } }, status: :unprocessable_entity
      end

      items = ids.filter_map do |id|
        NativeExecutionMedia.describe!(@actor, id)
      rescue ActiveRecord::RecordNotFound, NativeExecutionMedia::Conflict
        nil
      end
      payload = { schema_version: 1, items: items }
      if include_metadata
        valid_ids = items.map { |item| item.fetch("post_id") }
        payload[:metadata] = NativeExecutionMedia.metadata_for(@actor, valid_ids)
      end
      render json: payload
    end

    def original
      authenticate!(scope: "core.library.read")
      return if performed?

      post = Post.find(path_id(params[:post_id]))
      return head :not_found if post.status == "deleted"
      return head :not_found unless post.can_be_seen_by?(@actor)
      if (post.is_pending? || post.is_held?) && post.user_id != @actor.id && !@actor.is_janitor_or_higher?
        return head :not_found
      end

      operation = Ingestion.find_by(post_id: post.id, file_ext: post.file_ext)
      return head :not_found unless operation && TYPES.key?(post.file_ext)

      bytes = operation.original
      return head :service_unavailable unless bytes.present? && Digest::SHA256.hexdigest(bytes) == operation.sha256

      response.headers["Content-Security-Policy"] = "default-src 'none'; sandbox"
      response.headers["X-Content-Type-Options"] = "nosniff"
      response.headers["ETag"] = %("sha256:#{operation.sha256}")
      response.headers["X-Booeluo-SHA256"] = operation.sha256
      response.headers["X-Booeluo-MD5"] = post.md5
      response.headers["X-Booeluo-Post-Id"] = post.id.to_s
      response.headers["X-Booeluo-Post-Status"] = post.status
      send_data bytes, disposition: "inline", type: TYPES.fetch(post.file_ext), filename: "#{post.md5}.#{post.file_ext}"
    end

    def add_tags
      authenticate!(scope: "core.library.write")
      return if performed?

      unless request.media_type == "application/json"
        return render json: { error: { code: "invalid_request" } }, status: :bad_request
      end

      body = request.request_parameters
      idem_key = body["idempotency_key"].to_s
      add_list = body["add_tags"]
      expected_digest = body["expected_tag_digest"]

      unless idem_key.match?(/\A[a-zA-Z0-9._:-]{1,128}\z/) &&
          add_list.is_a?(Array) && add_list.length.between?(1, 64) &&
          add_list.all? { |t| t.is_a?(String) && t.match?(/\A[\p{L}\p{N}_():\-]{1,80}\z/) && !t.start_with?("-") } &&
          (expected_digest.nil? || (expected_digest.is_a?(String) && expected_digest.match?(/\Asha256:[0-9a-f]{64}\z/)))
        return render json: { error: { code: "invalid_request" } }, status: :unprocessable_entity
      end

      normalized_add = add_list.map { |t| t.strip.downcase }.uniq
      request_digest = Digest::SHA256.hexdigest(JSON.generate({
        add_tags: normalized_add.sort,
        expected_tag_digest: expected_digest
      }))

      post_id = path_id(params[:post_id])
      result = nil
      conflict_code = nil

      ActiveRecord::Base.transaction do
        post = Post.lock.find(post_id)
        raise ActiveRecord::RecordNotFound if post.status == "deleted" || !post.can_be_seen_by?(@actor)

        existing = TagWriteback.find_by(actor_id: @actor.id, post_id: post.id, idempotency_key: idem_key)
        if existing
          if existing.request_digest != request_digest
            conflict_code = "idempotency_conflict"
            raise ActiveRecord::Rollback
          end
          result = existing.response_json
          next
        end

        current_tags = Tag.scan_tags(post.cached_tags.to_s).uniq.sort
        current_digest = tag_digest_for(current_tags)
        if expected_digest && expected_digest != current_digest
          conflict_code = "tag_conflict"
          raise ActiveRecord::Rollback
        end

        added = normalized_add - current_tags
        skipped = normalized_add & current_tags
        if added.any?
          merged = (current_tags + added).uniq
          post.update!(
            tags: merged.join(" "),
            updater_user_id: @actor.id,
            updater_ip_addr: request.remote_ip.presence || "127.0.0.1"
          )
          post.reload
        end

        final_tags = Tag.scan_tags(post.cached_tags.to_s).uniq.sort
        result = {
          "post_id" => post.id,
          "tags" => final_tags,
          "added" => added,
          "skipped" => skipped,
          "tag_digest" => tag_digest_for(final_tags),
          "revision" => post.tag_history.count
        }
        TagWriteback.create!(
          post_id: post.id,
          actor_id: @actor.id,
          idempotency_key: idem_key,
          request_digest: request_digest,
          response_json: result
        )
      end

      if conflict_code
        return render json: { error: { code: conflict_code } }, status: :conflict
      end
      render json: result, status: :ok
    rescue ActiveRecord::RecordNotUnique
      render json: { error: { code: "idempotency_conflict" } }, status: :conflict
    end

    private

    def readable_post_scope
      scope = Post.available
      return scope if @actor.is_janitor_or_higher?

      scope.where("user_id = ? OR (status <> 'pending' AND is_held IS NOT TRUE)", @actor.id)
    end

    def readable_post?(post)
      return false unless post.can_be_seen_by?(@actor)

      !(post.is_pending? || post.is_held?) || post.user_id == @actor.id || @actor.is_janitor_or_higher?
    end

    def legacy_tag_search(scope, query)
      query.to_s.split.first(6).each do |tag|
        clean = tag.downcase
        next unless clean.match?(/\A[\p{L}\p{N}_():\-]{1,80}\z/)

        scope = scope.where("cached_tags LIKE ?", "%#{Post.sanitize_sql_like(clean)}%")
      end
      scope
    end

    # The deployment can supply additional visibility rules in can_be_seen_by?.
    # Look ahead by one *visible* row. Never publish a cursor for a hidden ID.
    def visible_post_window(scope, limit, oldest)
      result = []
      window = scope.reorder(id: oldest ? :asc : :desc)
      batch_size = [limit + 1, 32].max
      64.times do
        rows = window.limit(batch_size).to_a
        rows.each do |post|
          result << post if yield(post)
          return result if result.size > limit
        end
        return result if rows.size < batch_size

        window = scope.where(oldest ? "id > ?" : "id < ?", rows.last.id)
          .reorder(id: oldest ? :asc : :desc)
      end
      # Avoid an unbounded scan under a restrictive custom visibility policy.
      nil
    end

    def bearer_request?
      request.authorization.present?
    end

    def authenticate!(scope:)
      @bearer_claims = nil
      @session_token = nil
      if request.authorization.present?
        raise Oidc::Error unless request.authorization.match?(/\ABearer [^ ]{1,8192}\z/)

        @bearer_claims = Oidc.new.access_token(request.authorization.delete_prefix("Bearer "), scope: scope)
        @actor = Identity.user_for(@bearer_claims)
      else
        @session_token = session[:core_token]
        @actor = Session.resolve(@session_token)
      end
      unless @actor&.is_member_or_higher?
        response.headers["WWW-Authenticate"] = "Bearer"
        render json: { error: { code: "authentication_required" } }, status: :unauthorized
      end
    end

    # Serialize personal writes with suspension, unlink and concurrent first
    # writes. A bearer may have expired while waiting for the account lock.
    def with_library_actor
      Account.transaction do
        Account.active.lock.find(@actor.id)
        raise Oidc::Error if @bearer_claims && @bearer_claims.fetch("exp") <= Time.current.to_i
        actor = @bearer_claims ? Identity.user_for(@bearer_claims) : Session.resolve(@session_token)
        raise ActiveRecord::RecordNotFound unless actor&.id == @actor.id && actor.is_member_or_higher?
        @actor = actor
        yield
      end
    end

    def path_id(value)
      raise ActiveRecord::RecordNotFound unless value.is_a?(String) &&
        value.match?(/\A[1-9][0-9]{0,18}\z/) && value.to_i < 2**63

      value.to_i
    end

    def tag_digest_for(sorted_tags)
      "sha256:#{Digest::SHA256.hexdigest(sorted_tags.join(' '))}"
    end

    def posts_json(posts, favorites_only: false)
      return [] if posts.empty?

      ids = posts.map(&:id)
      favorited = favorites_only ? ids.to_set : PostFavorite.filter(Post.where(id: ids), @actor.id).pluck(:id).to_set
      tags = posts.to_h { |post| [post.id, Tag.scan_tags(post.cached_tags).sort] }
      types = TagLookup.types_for(tags.values.flatten.uniq)
      posts.map do |post|
        names = tags.fetch(post.id)
        post_json(post, names, types.slice(*names), favorited.include?(post.id))
      end
    end

    def post_json(post, sorted_tags, tag_types, favorite)
      {
        id: post.id,
        md5: post.md5,
        file_ext: post.file_ext,
        file_size: post.file_size,
        width: post.width,
        height: post.height,
        rating: post.rating,
        status: post.status,
        tags: sorted_tags,
        tag_types: tag_types,
        tag_digest: tag_digest_for(sorted_tags),
        is_favorite: favorite,
        score: post.score,
        author_id: post.user_id,
        created_at: post.created_at&.utc&.iso8601,
        preview_url: "/core/v1/posts/#{post.id}/preview",
        original_url: "/core/v1/posts/#{post.id}/original"
      }
    end

    def ingestion_json(op)
      {
        ingestion_id: op.id,
        post_id: op.post_id,
        sha256: op.sha256,
        file_size: op.byte_count,
        content_type: TYPES.fetch(op.file_ext, "application/octet-stream"),
        status: op.post_id ? "published" : "pending",
        tags: op.tags,
        rating: op.rating,
        created_at: op.created_at&.utc&.iso8601
      }
    end
  end
end
