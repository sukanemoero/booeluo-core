module Core
  class RegistryController < ActionController::Base
    class InvalidCursor < StandardError; end

    wrap_parameters false
    protect_from_forgery with: :exception
    before_action :private_response
    before_action :authenticate, except: [:capabilities, :readiness]
    rescue_from Oidc::Error, HttpsJson::Error, with: :unauthorized
    rescue_from ActiveRecord::RecordNotFound do
      problem("not_found", :not_found)
    end
    rescue_from Registry::Invalid, ActionController::ParameterMissing, ActiveRecord::RecordInvalid do
      problem("invalid_request", :unprocessable_entity)
    end
    rescue_from InvalidCursor do
      problem("invalid_cursor", :unprocessable_entity)
    end
    rescue_from Registry::Stale, ActiveRecord::RecordNotUnique do
      problem("conflict", :conflict)
    end
    rescue_from Registry::InUse do
      problem("resource_in_use", :conflict)
    end
    rescue_from ActiveRecord::Deadlocked, ActiveRecord::SerializationFailure do
      problem("conflict", :conflict)
    end
    rescue_from ActionController::InvalidAuthenticityToken do
      problem("invalid_csrf", :forbidden)
    end

    def capabilities
      render json: { version: "1", authentication_configured: Oidc.configured?,
        resource_registry: true, registry_snapshots: true, service_delegation: ExecutionGrant.configured?,
        ingestion: IngestionGate.available?,
        registry_bearer_writes: true, registry_acl_api: true,
        library_api: true, execution_authz_check: true,
        native_execution_media: ExecutionGrant.configured? && ExecutionGrant.require_peer_san?,
        ux_features: { build_info_v1: true, preferences_v1: Preference.table_exists?,
          resource_impact_v1: true, favorites_v1: PostFavorite.table_exists?, post_filters_v1: true, tag_aliases_v1: true,
          trash_v1: TrashEntry.table_exists?, pools_v1: Collection.table_exists?, smart_collections_v1: Collection.table_exists? },
        personal_analysis_profile: true,
        personal_search_profile: true }
    end

    def readiness
      database = ApplicationRecord.with_connection do |connection|
        connection.select_value(<<~SQL)
          SELECT to_regclass('core_resources') IS NOT NULL
            AND to_regclass('core_registry_import_revisions') IS NOT NULL
            AND to_regclass('core_identity_revocations') IS NOT NULL
        SQL
      end
      ingestion_ready = IngestionGate.available? && IngestionWorkers.ready?
      # Only an explicit opt-out distinguishes an intentionally disabled pipeline
      # from a missing setting or an enabled pipeline with unhealthy workers.
      enabled = { "1" => true, "0" => false }[ENV["CORE_DIRECT_INGESTION"]]
      render json: { registry: database, ingestion: ingestion_ready, ingestion_enabled: enabled }.compact,
        status: database ? :ok : :service_unavailable
    rescue ActiveRecord::ConnectionNotEstablished, ActiveRecord::StatementInvalid
      problem("database_unavailable", :service_unavailable)
    end

    def index
      kind = params[:kind]
      query = params[:q]
      state = params[:state]
      workflow_contract = params[:workflow_contract]
      raise Registry::Invalid if kind && !Resource::KINDS.include?(kind)
      raise Registry::Invalid if query && !(query.is_a?(String) && query.length.between?(1, 120) && !query.match?(/[[:cntrl:]]/))
      if workflow_contract
        raise Registry::Invalid unless RegistryConfig::WORKFLOW_CONTRACTS.include?(workflow_contract)
        raise Registry::Invalid if kind && kind != "profile"
      end

      rows = viewable(include_archived: state == "archived")
      rows = rows.where(kind: kind) if kind
      rows = rows.where(kind: "profile") if workflow_contract && !kind
      rows = rows.where("name ILIKE ?", "%#{Resource.sanitize_sql_like(query)}%") if query
      rows = case state
      when nil then rows
      when "draft" then rows.where(active_revision_id: nil)
      when "active" then rows.where.not(active_revision_id: nil)
      when "archived" then rows.where.not(archived_at: nil)
      else raise Registry::Invalid
      end
      if workflow_contract
        contract_sql = if workflow_contract == "search"
          "COALESCE(rev.settings->>'workflow_contract', 'analysis') = 'search'"
        else
          "COALESCE(rev.settings->>'workflow_contract', 'analysis') = 'analysis'"
        end
        rows = rows.where(<<~SQL)
          EXISTS (
            SELECT 1 FROM core_revisions rev
            WHERE rev.id = COALESCE(
              core_resources.active_revision_id,
              (SELECT MAX(r2.id) FROM core_revisions r2 WHERE r2.resource_id = core_resources.id)
            )
            AND #{contract_sql}
          )
        SQL
      end
      total = rows.count
      paged = rows.where(rows.arel_table[:id].gt(cursor_id)).order(:id).limit(51).to_a
      items = paged.first(50)
      creds_by_id = preload_credentials(items)
      contracts_by_id = preload_profile_contracts(items)
      render json: {
        items: items.map { |resource| summary(resource, creds_by_id: creds_by_id, contracts_by_id: contracts_by_id) },
        next: (items.last.id.to_s if paged.length > 50),
        total: total
      }
    end

    def show
      resource = viewable(include_archived: true).find(resource_id)
      render json: summary(resource)
    end

    def history
      order = params[:order].presence || "asc"
      raise Registry::Invalid unless %w[asc desc].include?(order)
      resource = viewable(include_archived: true).find(resource_id)
      scope = Revision.where(resource_id: resource.id)
      total = scope.count
      scoped = if order == "desc"
        (cursor_id > 0 ? scope.where("id < ?", cursor_id) : scope).order(id: :desc)
      else
        scope.where("id > ?", cursor_id).order(id: :asc)
      end
      rows = scoped.select(:id, :resource_id, :kind, :created_by, :created_at).limit(51).to_a
      result = page_items(rows) do |revision|
        revision.as_json(only: [:id, :resource_id, :kind, :created_by, :created_at])
          .merge("is_active" => resource.active_revision_id == revision.id)
      end
      render json: result.merge(total: total)
    end

    def revision
      graph = resolver.revision!(resource_id, path_id(params[:revision_id]))
      rev = graph.first
      if params[:view] == "editor"
        can_edit = Resource.permitted(@actor, "edit", include_archived: true, authenticated: @authenticated).exists?(id: rev.resource_id) ||
          Resource.permitted(@actor, "manage", include_archived: true, authenticated: @authenticated).exists?(id: rev.resource_id)
        raise ActiveRecord::RecordNotFound unless can_edit

        render json: {
          id: rev.id, resource_id: rev.resource_id, kind: rev.kind,
          created_at: rev.created_at,
          settings: RegistryConfig.editor_settings(rev.kind, rev.settings),
          dependency_id: rev.dependency_id, bindings: Snapshot.bindings(rev)
        }
      else
        render json: Snapshot.revision_payload(rev, endpoint: true)
      end
    end

    def dependencies
      graph = if params.key?(:revision_id)
        resolver.revision!(resource_id, path_id(params[:revision_id]))
      else
        resolver.active!(resource_id, permission: "view")
      end
      render json: Snapshot.payload(graph, endpoint: true)
    end

    def impact
      # Rails reserves params[:action] for the routed controller action.
      query = request.query_parameters
      raise Registry::Invalid unless (query.keys - %w[action revision_id]).empty?
      if query.key?("revision_id")
        revision = query["revision_id"]
        raise Registry::Invalid unless revision.is_a?(String) && revision.match?(/\A[1-9][0-9]{0,15}\z/)
        revision_id = revision.to_i
      end
      render json: registry.impact(resource_id, action: query["action"], revision_id: revision_id)
    end

    def snapshot
      render json: Snapshot.payload(resolver.active!(resource_id), endpoint: false)
    end

    def resolve
      revision = resolver.active!(resource_id).first
      render json: { resource_id: revision.resource_id, revision_id: revision.id, kind: revision.kind }
    end

    # Preferences belong to the current Core account, not to the registry
    # owner or a deployment-global default. They confer no execution grant.
    def analysis_profile
      raise Registry::Invalid unless request.query_parameters.empty?
      render json: analysis_preferences.read
    end

    def update_analysis_profile
      raise Registry::Invalid unless request.query_parameters.empty?
      body = body_params(%w[generation resource_id revision_id])
      raise Registry::Invalid unless body.keys.sort == %w[generation resource_id revision_id]
      render json: analysis_preferences.update!(generation: body["generation"],
        resource_id: body["resource_id"], revision_id: body["revision_id"])
    end

    def search_profile
      raise Registry::Invalid unless request.query_parameters.empty?
      render json: search_preferences.read
    end

    def update_search_profile
      raise Registry::Invalid unless request.query_parameters.empty?
      body = body_params(%w[generation resource_id revision_id])
      raise Registry::Invalid unless body.keys.sort == %w[generation resource_id revision_id]
      render json: search_preferences.update!(generation: body["generation"],
        resource_id: body["resource_id"], revision_id: body["revision_id"])
    end

    def create
      body = body_params(%w[kind name settings dependency_id bindings])
      resource, revision = registry.create!(name: body["name"], kind: body["kind"],
        **revision_args(body))
      render json: summary(resource).merge(draft_revision_id: revision.id), status: :created
    end

    def update
      body = body_params(%w[generation name])
      resource = registry.rename!(resource_id, generation: body["generation"], name: body["name"])
      render json: summary(resource)
    end

    def revise
      body = body_params(%w[generation settings dependency_id bindings])
      resource, revision = registry.revise!(resource_id, generation: body["generation"],
        **revision_args(body))
      render json: summary(resource).merge(draft_revision_id: revision.id), status: :created
    end

    def activate
      body = body_params(%w[generation revision_id])
      resource, changed = registry.activate_with_status!(resource_id, generation: body["generation"],
        revision_id: body["revision_id"])
      render json: summary(resource).merge(changed: changed)
    end

    def pause_state
      body = body_params(%w[generation paused])
      resource = registry.set_paused!(resource_id, generation: body["generation"], paused: body["paused"])
      render json: summary(resource)
    end

    def archive
      body = body_params(%w[generation])
      resource = registry.archive!(resource_id, generation: body["generation"])
      render json: summary(resource)
    end

    def permissions
      render json: registry.permissions_for(resource_id, after: cursor_id)
    end

    def effective_permissions
      target = params[:user_id].present? ? path_id(params[:user_id]) : nil
      render json: registry.effective_permissions_for(resource_id, target_user_id: target)
    end

    def update_permissions
      if @bearer_claims && ENV["CORE_EXECUTION_REQUIRE_AAL2"] != "0" && @bearer_claims["acr"] != "aal2"
        return problem("step_up_required", :forbidden)
      end

      body = body_params(%w[generation ops])
      resource = registry.batch_change_grants!(resource_id, generation: body["generation"], ops: body["ops"])
      render json: summary(resource)
    end

    def principals
      query = params[:q].to_s.strip
      kind = params[:type].to_s
      if query.match?(/[[:cntrl:]]/) || query.length > 80
        raise Registry::Invalid
      end

      items = []
      if kind.blank? || kind == "user"
        users = User.joins("INNER JOIN core_accounts ON core_accounts.user_id = users.id")
          .where("core_accounts.state = 'active'")
        users = users.where("users.name ILIKE ?", "%#{User.sanitize_sql_like(query)}%") if query.present?
        users.order("users.id").limit(20).each do |u|
          items << { type: "user", id: u.id, name: u.name }
        end
      end
      if kind.blank? || kind == "group"
        groups = Group.all
        groups = groups.where("name ILIKE ?", "%#{Group.sanitize_sql_like(query)}%") if query.present?
        groups.order(:id).limit(20).each do |g|
          items << { type: "group", id: g.id, name: g.name }
        end
      end
      render json: { items: items.first(20) }
    end

    private

    def verify_authenticity_token
      super unless request.authorization.present?
    end

    def authenticate
      @bearer_claims = nil
      authorization = request.authorization
      @actor = if authorization.present?
        return unauthorized unless authorization.match?(/\ABearer [^ ]{1,8192}\z/)

        scope = if %w[create update revise activate pause_state archive update_permissions].include?(action_name)
          "core.registry.write"
        elsif %w[resolve snapshot analysis_profile update_analysis_profile search_profile update_search_profile].include?(action_name)
          "core.registry.use"
        else
          "core.registry.read"
        end
        claims = Oidc.new.access_token(authorization.delete_prefix("Bearer "), scope: scope)
        @bearer_claims = claims
        @authenticated = Identity.verified(claims)
        Identity.user_for(claims)
      else
        token = session[:core_token]
        @authenticated = Session.for_token(token)
          .where("expires_at > statement_timestamp() AT TIME ZONE 'UTC' AND idle_until > statement_timestamp() AT TIME ZONE 'UTC'")
        Session.resolve(token)
      end
      unauthorized unless @actor && @actor.is_member_or_higher?
    end

    def body_params(allowed)
      raise Registry::Invalid unless request.media_type == "application/json"

      body = request.request_parameters
      raise Registry::Invalid unless (body.keys - allowed).empty?

      body
    end

    def revision_args(body)
      { settings: body["settings"], dependency_id: body["dependency_id"], bindings: body.fetch("bindings", []) }
    end

    def summary(resource, creds_by_id: nil, contracts_by_id: nil)
      data = resource.as_json(only: [:id, :kind, :name, :generation, :active_revision_id, :archived_at, :paused])
      if resource.kind == "connection"
        owned = creds_by_id ? creds_by_id[resource.id] : ResourceCredential.find_by(resource_id: resource.id)
        data["credential_ref"] = owned.credential_ref if owned
      elsif resource.kind == "profile"
        contract_info = contracts_by_id ? contracts_by_id[resource.id] : preload_profile_contracts([resource])[resource.id]
        if contract_info
          data["workflow_contract"] = contract_info[:workflow_contract] if contract_info[:workflow_contract]
          data["workflow_version"] = contract_info[:workflow_version] if contract_info[:workflow_version]
        end
      end
      data
    end

    def preload_credentials(resources)
      conn_ids = resources.select { |r| r.kind == "connection" }.map(&:id)
      return {} if conn_ids.empty?
      ResourceCredential.where(resource_id: conn_ids).index_by(&:resource_id)
    end

    def preload_profile_contracts(resources)
      profiles = resources.select { |r| r.kind == "profile" }
      return {} if profiles.empty?
      active_ids = profiles.filter_map(&:active_revision_id)
      missing_resource_ids = profiles.select { |p| p.active_revision_id.nil? }.map(&:id)
      latest_ids = if missing_resource_ids.any?
        Revision.where(resource_id: missing_resource_ids).group(:resource_id).maximum(:id).values
      else
        []
      end
      rev_ids = (active_ids + latest_ids).uniq
      return {} if rev_ids.empty?
      revs = Revision.where(id: rev_ids).select(:id, :resource_id, :settings).index_by(&:resource_id)
      revs.transform_values do |rev|
        {
          workflow_contract: rev.settings["workflow_contract"],
          workflow_version: rev.settings["workflow_version"]
        }
      end
    end

    def viewable(include_archived: false)
      Resource.permitted(@actor, "view", include_archived: include_archived, authenticated: @authenticated)
    end

    def analysis_preferences
      AnalysisPreferences.new(@actor, authenticated: @authenticated)
    end

    def search_preferences
      SearchPreferences.new(@actor, authenticated: @authenticated)
    end

    def resolver
      Snapshot.new(@actor, authenticated: @authenticated)
    end

    def registry
      Registry.new(@actor, authenticated: @authenticated)
    end

    def resource_id
      path_id(params[:id])
    end

    def path_id(value)
      raise ActiveRecord::RecordNotFound unless value.is_a?(String) &&
        value.match?(/\A[1-9][0-9]{0,18}\z/) && value.to_i < 2**63

      value.to_i
    end

    def page(rows)
      rows = rows.where(rows.arel_table[:id].gt(cursor_id)).order(:id).limit(51).to_a
      page_items(rows) { |item| yield item }
    end

    def cursor_id
      cursor = params.fetch(:after, "0")
      unless cursor.is_a?(String) && cursor.match?(/\A[0-9]{1,19}\z/) && cursor.to_i < 2**63
        raise InvalidCursor
      end

      cursor.to_i
    end

    def page_items(rows)
      items = rows.first(50)
      { items: items.map { |item| yield item }, next: (items.last.id.to_s if rows.length > 50) }
    end

    def private_response
      response.headers["Cache-Control"] = "no-store"
    end

    def unauthorized
      response.headers["WWW-Authenticate"] = "Bearer"
      problem("authentication_required", :unauthorized)
    end

    def problem(code, status)
      render json: { error: { code: code } }, status: status
    end
  end
end
